from __future__ import annotations

import time

import psycopg
from psycopg.rows import dict_row

from app.config import Target
from app.db.base import Adapter, link_blockers
from app.models import DBSession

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

    def kill(self, session_id: str, mode: str) -> str:
        fn = "pg_cancel_backend" if mode == "cancel" else "pg_terminate_backend"
        pid = int(session_id)
        # Kill needs write-capable signalling; read-only transaction does not block it,
        # but keep the same connection settings for the statement timeout.
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(f"SELECT {fn}(%s) AS ok", (pid,))  # fn is from a fixed whitelist
            ok = cur.fetchone()["ok"]
        return f"{fn}({pid}) -> {ok}"
