from __future__ import annotations

import time
from typing import get_args

import psycopg
from psycopg.rows import dict_row

from app.config import Target
from app.db.base import Adapter, UnsupportedOrder, link_blockers
from app.db.replication import build_status
from app.models import DBSession, OrderBy, ReplicationStatus, StatementStat, TopSql

SESSIONS_SQL = """
SELECT pid::text AS id,
       usename AS "user",
       datname AS database,
       application_name AS application,
       client_addr::text AS client,
       state,
       concat_ws(':', wait_event_type, wait_event) AS wait_event,
       EXTRACT(EPOCH FROM (now() - CASE WHEN state = 'active'
                                        THEN query_start ELSE state_change END))::float8
           AS duration_seconds,
       left(query, 4000) AS query,
       ARRAY(SELECT b::text FROM unnest(pg_blocking_pids(pid)) AS b) AS blocked_by
  FROM pg_stat_activity
 WHERE backend_type = 'client backend'
   AND pid <> pg_backend_pid()
"""


# Active client sessions grouped by what they wait on; no wait reported means running on CPU.
WAITS_SQL = """
SELECT coalesce(wait_event_type, 'CPU') AS wait_type,
       coalesce(wait_event, 'on CPU / running') AS wait_event,
       count(*)::int AS sessions
  FROM pg_stat_activity
 WHERE backend_type = 'client backend'
   AND state = 'active'
   AND pid <> pg_backend_pid()
 GROUP BY 1, 2
"""


def sample_waits(conn: psycopg.Connection, samples: int, interval_ms: int) -> list[list[tuple[str, str, int]]]:
    """Take `samples` snapshots of WAITS_SQL, `interval_ms` apart. `conn` must use dict_row."""
    out = []
    for i in range(samples):
        if i:
            time.sleep(interval_ms / 1000)
        rows = conn.execute(WAITS_SQL).fetchall()
        out.append([(r["wait_type"], r["wait_event"], r["sessions"]) for r in rows])
    return out


# {cur} is the server's own WAL position: pg_current_wal_lsn() on a primary, the replay LSN on a standby
# (pg_current_wal_lsn() raises during recovery). pg_stat_replication needs pg_monitor or superuser for full detail.
REPLICAS_SQL = """
SELECT application_name AS name, client_addr::text AS client, state, sync_state,
       pg_wal_lsn_diff({cur}, sent_lsn)::bigint   AS sent_lag_bytes,
       pg_wal_lsn_diff({cur}, write_lsn)::bigint  AS write_lag_bytes,
       pg_wal_lsn_diff({cur}, flush_lsn)::bigint  AS flush_lag_bytes,
       pg_wal_lsn_diff({cur}, replay_lsn)::bigint AS replay_lag_bytes,
       EXTRACT(EPOCH FROM write_lag)::float8      AS write_lag_seconds,
       EXTRACT(EPOCH FROM flush_lag)::float8      AS flush_lag_seconds,
       EXTRACT(EPOCH FROM replay_lag)::float8     AS replay_lag_seconds
  FROM pg_stat_replication
"""

SLOTS_SQL = """
SELECT slot_name, slot_type, active,
       pg_wal_lsn_diff({cur}, restart_lsn)::bigint AS retained_bytes,
       wal_status, safe_wal_size::bigint AS safe_wal_size
  FROM pg_replication_slots
"""

# Caught up (everything received is replayed) means no lag, even if the last commit is old (idle primary).
STANDBY_SQL = """
SELECT (SELECT status FROM pg_stat_wal_receiver LIMIT 1)      AS receiver_status,
       (SELECT sender_host FROM pg_stat_wal_receiver LIMIT 1) AS sender_host,
       CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn() THEN 0
            ELSE EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp()) END::float8 AS replay_lag_seconds,
       EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp())::float8 AS last_replay_age_seconds,
       pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())::bigint AS replay_backlog_bytes,
       pg_is_wal_replay_paused() AS replay_paused
"""


# ---- pg_stat_statements ---------------------------------------------------------------------
# Column names are the ones present in PostgreSQL 13-18 (total_exec_time etc.); the version-specific I/O timing
# columns (renamed in 17) are deliberately not used.

# ORDER BY expressions come from this whitelist only, never from user input.
ORDER_EXPR = {
    "total_time": "total_exec_time",
    "mean_time": "mean_exec_time",
    "calls": "calls",
    "rows": "rows",
    "reads": "shared_blks_read",
    "gets": "(shared_blks_hit + shared_blks_read)",
    "temp": "(temp_blks_read + temp_blks_written)",
    "wal": "wal_bytes",
}

# Statements that are just monitoring (this gateway's own queries, exporters, psql \d ...) drown out real workload.
MONITORING_RE = ("(pg_stat_activity|pg_stat_replication|pg_replication_slots|pg_stat_wal_receiver|pg_stat_statements"
                 "|pg_blocking_pids|pg_is_in_recovery|pg_current_wal_lsn|pg_last_wal)")

TOP_SQL = """
SELECT queryid::text AS queryid,
       pg_get_userbyid(userid) AS "user",
       (SELECT datname FROM pg_database WHERE oid = dbid) AS database,
       left(query, 2000) AS query,
       calls::bigint AS calls,
       total_exec_time::float8 AS total_ms,
       mean_exec_time::float8 AS mean_ms,
       max_exec_time::float8 AS max_ms,
       stddev_exec_time::float8 AS stddev_ms,
       rows::bigint AS rows,
       (rows::float8 / NULLIF(calls, 0))::float8 AS rows_per_call,
       (100 * total_exec_time / NULLIF((SELECT sum(total_exec_time) FROM pg_stat_statements), 0))::float8
           AS pct_of_total_time,
       (100 * shared_blks_hit::float8 / NULLIF(shared_blks_hit + shared_blks_read, 0))::float8 AS cache_hit_pct,
       (shared_blks_read * current_setting('block_size')::bigint)::bigint AS shared_read_bytes,
       (shared_blks_hit + shared_blks_read)::bigint AS logical_reads,
       ((temp_blks_read + temp_blks_written) * current_setting('block_size')::bigint)::bigint AS temp_bytes,
       wal_bytes::bigint AS wal_bytes
  FROM pg_stat_statements
 WHERE calls >= %(min_calls)s
   AND (%(database)s::text IS NULL OR dbid = (SELECT oid FROM pg_database WHERE datname = %(database)s::text))
   AND (%(include_monitoring)s OR query !~ %(monitoring_re)s)
 ORDER BY {order} DESC NULLS LAST, queryid
 LIMIT %(limit)s
"""


def fetch_top_sql(conn: psycopg.Connection, order_by: str, limit: int, min_calls: int,
                  include_monitoring: bool, database: str | None) -> TopSql:
    """Top statements from pg_stat_statements, or an `available=False` result that says how to enable it.

    `conn` must use dict_row. Raises KeyError for an order_by outside the whitelist.
    """
    if order_by not in ORDER_EXPR:
        if order_by in get_args(OrderBy):
            raise UnsupportedOrder(f"order_by '{order_by}' is not available for PostgreSQL")
        raise KeyError(order_by)  # not a known ordering at all: never reaches the SQL
    order = ORDER_EXPR[order_by]
    db = conn.execute("SELECT current_database() AS d").fetchone()["d"]
    if not conn.execute("SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'").fetchone():
        return TopSql(available=False, order_by=order_by, reason=(
            f"pg_stat_statements is not installed in database '{db}'. Run CREATE EXTENSION pg_stat_statements; there "
            "(and add pg_stat_statements to shared_preload_libraries, then restart, if it is not loaded yet)."))
    try:
        rows = conn.execute(TOP_SQL.format(order=order), {
            "min_calls": min_calls, "database": database, "include_monitoring": include_monitoring,
            "monitoring_re": MONITORING_RE, "limit": limit}).fetchall()
    except psycopg.errors.ObjectNotInPrerequisiteState:
        return TopSql(available=False, order_by=order_by, reason=(
            "pg_stat_statements is installed but not loaded. Add it to shared_preload_libraries in postgresql.conf "
            "and restart PostgreSQL."))
    info = conn.execute("SELECT EXTRACT(EPOCH FROM now() - stats_reset)::float8 AS since, dealloc "
                        "FROM pg_stat_statements_info").fetchone()
    return TopSql(
        available=True,
        order_by=order_by,  # type: ignore[arg-type]
        stats_since_seconds=info["since"] if info else None,
        evicted=int(info["dealloc"]) if info and info["dealloc"] is not None else None,
        limited_visibility=any(r["query"] == "<insufficient privilege>" for r in rows),
        statements=[StatementStat(**{**r, "pct_of_total_time": r["pct_of_total_time"] or 0.0,
                                     "rows_per_call": r["rows_per_call"] or 0.0}) for r in rows],
    )


def fetch_replication(conn: psycopg.Connection) -> ReplicationStatus:
    """Replication status of the server `conn` points at. `conn` must use dict_row."""
    in_recovery = conn.execute("SELECT pg_is_in_recovery() AS r").fetchone()["r"]
    cur = "pg_last_wal_replay_lsn()" if in_recovery else "pg_current_wal_lsn()"
    replicas = conn.execute(REPLICAS_SQL.format(cur=cur)).fetchall()
    slots = conn.execute(SLOTS_SQL.format(cur=cur)).fetchall()
    standby = conn.execute(STANDBY_SQL).fetchone() if in_recovery else None
    return build_status("standby" if in_recovery else "primary", replicas, slots, standby)


class PostgresAdapter(Adapter):
    def __init__(self, target: Target) -> None:
        self.target = target

    def _connect(self) -> psycopg.Connection:
        t = self.target
        return psycopg.connect(
            host=t.host,
            port=t.port,
            dbname=t.database,
            user=t.user,
            password=t.password,
            connect_timeout=5,
            application_name="mobile-dba",
            row_factory=dict_row,
            options="-c statement_timeout=10000 -c default_transaction_read_only=on",
        )

    def list_sessions(self) -> list[DBSession]:
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(SESSIONS_SQL)
            rows = [DBSession(**r) for r in cur.fetchall()]
        return link_blockers(rows)

    def wait_samples(self, samples: int, interval_ms: int) -> list[list[tuple[str, str, int]]]:
        with self._connect() as conn:
            return sample_waits(conn, samples, interval_ms)

    def replication_status(self) -> ReplicationStatus:
        with self._connect() as conn:
            return fetch_replication(conn)

    def top_sql(self, order_by: str, limit: int, min_calls: int, include_monitoring: bool,
                database: str | None) -> TopSql:
        with self._connect() as conn:
            return fetch_top_sql(conn, order_by, limit, min_calls, include_monitoring, database)

    def kill(self, session_id: str, mode: str) -> str:
        fn = "pg_cancel_backend" if mode == "cancel" else "pg_terminate_backend"
        pid = int(session_id)
        # Kill needs write-capable signalling; read-only transaction does not block it,
        # but keep the same connection settings for the statement timeout.
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(f"SELECT {fn}(%s) AS ok", (pid,))  # fn is from a fixed whitelist
            ok = cur.fetchone()["ok"]
        return f"{fn}({pid}) -> {ok}"
