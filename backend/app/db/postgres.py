from __future__ import annotations

import time

import psycopg
from psycopg.rows import dict_row

from app.config import Target
from app.db.base import Adapter, link_blockers
from app.db.replication import build_status
from app.models import DBSession, ReplicationStatus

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

    def kill(self, session_id: str, mode: str) -> str:
        fn = "pg_cancel_backend" if mode == "cancel" else "pg_terminate_backend"
        pid = int(session_id)
        # Kill needs write-capable signalling; read-only transaction does not block it,
        # but keep the same connection settings for the statement timeout.
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(f"SELECT {fn}(%s) AS ok", (pid,))  # fn is from a fixed whitelist
            ok = cur.fetchone()["ok"]
        return f"{fn}({pid}) -> {ok}"
