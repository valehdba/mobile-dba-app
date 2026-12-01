from __future__ import annotations

import oracledb

from app.config import Target
from app.db.base import Adapter, link_blockers
from app.models import DBSession

# Single-instance view. For RAC switch v$session -> gv$session and include inst_id in the id.
SESSIONS_SQL = """
SELECT s.sid, s.serial# AS serial, s.username, s.status, s.machine, s.program,
       s.event, s.wait_class, s.last_call_et,
       q.sql_text, s.blocking_session, b.serial# AS blocking_serial
  FROM v$session s
  LEFT JOIN v$sql q
         ON q.sql_id = s.sql_id AND q.child_number = s.sql_child_number
  LEFT JOIN v$session b
         ON b.sid = s.blocking_session
 WHERE s.type = 'USER'
   AND s.sid <> SYS_CONTEXT('USERENV', 'SID')
"""


def sessions_from_rows(rows: list[dict]) -> list[DBSession]:
    """Map SESSIONS_SQL rows (lower-case column keys) to sessions. Pure, so it is unit-testable."""
    sessions = []
    for r in rows:
        blocked_by = []
        if r["blocking_session"] is not None and r["blocking_serial"] is not None:
            blocked_by.append(f"{r['blocking_session']},{r['blocking_serial']}")
        sessions.append(
            DBSession(
                id=f"{r['sid']},{r['serial']}",
                user=r["username"],
                application=r["program"],
                client=r["machine"],
                state=(r["status"] or "").lower(),
                wait_event=r["event"] if r["wait_class"] != "Idle" else None,
                duration_seconds=float(r["last_call_et"] or 0),
                query=(r["sql_text"] or None),
                blocked_by=blocked_by,
            )
        )
    return link_blockers(sessions)


class OracleAdapter(Adapter):
    def __init__(self, target: Target) -> None:
        self.target = target

    def _connect(self) -> oracledb.Connection:
        t = self.target
        # Thin mode: no Oracle Client installation required.
        conn = oracledb.connect(user=t.user, password=t.password, dsn=t.dsn, tcp_connect_timeout=5)
        conn.call_timeout = 10_000
        return conn

    def list_sessions(self) -> list[DBSession]:
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(SESSIONS_SQL)
            cols = [d[0].lower() for d in cur.description]
            rows = [dict(zip(cols, r)) for r in cur.fetchall()]
        return sessions_from_rows(rows)

    def kill(self, session_id: str, mode: str) -> str:
        sid_s, serial_s = session_id.split(",")
        sid, serial = int(sid_s), int(serial_s)  # ints only: safe to inline in DDL
        # Oracle has no per-statement cancel via SQL; both modes end the session.
        stmt = f"ALTER SYSTEM KILL SESSION '{sid},{serial}' IMMEDIATE"
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(stmt)
        return stmt
