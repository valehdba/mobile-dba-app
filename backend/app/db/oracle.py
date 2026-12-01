from __future__ import annotations

from typing import get_args

import oracledb

from app.config import Target
from app.db.base import Adapter, UnsupportedOrder, link_blockers
from app.models import DBSession, OrderBy, StatementStat, TopSql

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


# ---- v$sqlstats (Top SQL) -------------------------------------------------------------------
# v$sqlstats is the cheap view: one row per sql_id, statistics kept even after the cursor ages out of v$sql. It has no
# per-call max / stddev, no temp or WAL figures, and no parsing schema, so the schema is fetched separately for just the
# rows we return. Query text is the first 1000 characters (sql_text). Needs Oracle 12.1+ (FETCH FIRST). Times are
# microseconds. Single instance (v$ not gv$).

# ORDER BY expressions come from this whitelist only, never from user input.
ORDER_EXPR = {
    "total_time": "s.elapsed_time",
    "mean_time": "(s.elapsed_time / NULLIF(s.executions, 0))",
    "calls": "s.executions",
    "rows": "s.rows_processed",
    "reads": "s.disk_reads",
    "gets": "s.buffer_gets",
    "cpu": "s.cpu_time",
}

# Dictionary / internal schemas: their recursive SQL otherwise tops every list.
SYSTEM_SCHEMAS = ("SYS", "SYSTEM", "DBSNMP", "SYSMAN", "OUTLN", "XDB", "WMSYS", "CTXSYS", "MDSYS", "ORDSYS",
                  "ORACLE_OCM", "APPQOSSYS", "AUDSYS", "LBACSYS", "DVSYS", "OJVMSYS", "GSMADMIN_INTERNAL")
_SCHEMA_LIST = ", ".join(f"'{s}'" for s in SYSTEM_SCHEMAS)  # constants above, never user input

# Monitoring noise: this gateway's own queries and common exporters.
MONITORING_RE = (r"(v\$session|v\$sqlstats|v\$sqlarea|v\$sql_|v\$parameter|v\$instance|v\$version|dba_users"
                 r"|all_procedures|dbms_lock)")

TOP_SQL = """
WITH s AS (
  SELECT sql_id,
         sql_text,  -- first 1000 chars; the CLOB sql_fulltext can overflow SQL's 4000-byte limit with multibyte text
         executions, elapsed_time, cpu_time, buffer_gets, disk_reads, rows_processed,
         RATIO_TO_REPORT(elapsed_time) OVER () AS elapsed_share
    FROM v$sqlstats
)
SELECT s.sql_id, s.sql_text, s.executions, s.elapsed_time, s.cpu_time, s.buffer_gets, s.disk_reads,
       s.rows_processed, s.elapsed_share
  FROM s
 WHERE s.executions >= :min_calls
   AND (:include_monitoring = 1
        OR (NOT REGEXP_LIKE(s.sql_text, :monitoring_re, 'i')
            AND s.sql_id NOT IN (SELECT sql_id FROM v$sqlarea WHERE parsing_schema_name IN ({schemas}))))
 ORDER BY {order} DESC NULLS LAST, s.sql_id
 FETCH FIRST :row_limit ROWS ONLY
"""

DEFAULT_BLOCK_SIZE = 8192
_MISSING_PRIVILEGE_CODES = (942, 1031)  # ORA-00942 table or view does not exist, ORA-01031 insufficient privileges
GRANT_HINT = ("The gateway user cannot read v$sqlstats / v$sqlarea. Grant it: GRANT SELECT ON sys.v_$sqlstats TO <user>; "
              "GRANT SELECT ON sys.v_$sqlarea TO <user>; (or GRANT SELECT_CATALOG_ROLE TO <user>;).")


def statements_from_rows(rows: list[dict], block_size: int, schemas: dict[str, str]) -> list[StatementStat]:
    """Map TOP_SQL rows (lower-case keys) to statements. Pure, so it is unit-testable."""
    out = []
    for r in rows:
        execs = int(r["executions"] or 0)
        total_ms = float(r["elapsed_time"] or 0) / 1000
        gets = int(r["buffer_gets"] or 0)
        reads = int(r["disk_reads"] or 0)
        rows_n = int(r["rows_processed"] or 0)
        out.append(StatementStat(
            queryid=r["sql_id"],
            user=schemas.get(r["sql_id"]),
            query=r["sql_text"] or "",
            calls=execs,
            total_ms=total_ms,
            mean_ms=total_ms / execs if execs else total_ms,
            cpu_ms=float(r["cpu_time"] or 0) / 1000,
            rows=rows_n,
            rows_per_call=rows_n / execs if execs else 0.0,
            pct_of_total_time=float(r["elapsed_share"] or 0) * 100,
            # classic per-statement buffer cache hit ratio; direct reads can make reads exceed gets, so clamp
            cache_hit_pct=None if gets == 0 else max(0.0, min(100.0, 100 * (1 - reads / gets))),
            shared_read_bytes=reads * block_size,
            logical_reads=gets,
        ))
    return out


def _error_code(exc: Exception) -> int | None:
    arg = exc.args[0] if exc.args else None
    return getattr(arg, "code", None)


def fetch_top_sql(conn: oracledb.Connection, order_by: str, limit: int, min_calls: int,
                  include_monitoring: bool, database: str | None = None) -> TopSql:
    """Top statements from v$sqlstats, or an `available=False` result that says which grant is missing.

    `database` is ignored (v$sqlstats shows the container you are connected to). Raises KeyError for an order_by
    outside the whitelist and UnsupportedOrder for orderings Oracle cannot provide (temp, wal).
    """
    if order_by not in ORDER_EXPR:
        if order_by in get_args(OrderBy):
            raise UnsupportedOrder(f"order_by '{order_by}' is not available for Oracle")
        raise KeyError(order_by)
    sql = TOP_SQL.format(order=ORDER_EXPR[order_by], schemas=_SCHEMA_LIST)
    try:
        with conn.cursor() as cur:
            cur.execute(sql, min_calls=min_calls, include_monitoring=1 if include_monitoring else 0,
                        monitoring_re=MONITORING_RE, row_limit=limit)
            cols = [d[0].lower() for d in cur.description]
            rows = [dict(zip(cols, r)) for r in cur.fetchall()]
    except oracledb.DatabaseError as exc:
        if _error_code(exc) in _MISSING_PRIVILEGE_CODES:
            return TopSql(source="v$sqlstats", available=False, order_by=order_by, reason=GRANT_HINT)
        raise

    block_size, schemas = DEFAULT_BLOCK_SIZE, {}
    with conn.cursor() as cur:
        try:  # best effort: a missing grant here only costs us the block size
            cur.execute("SELECT TO_NUMBER(value) FROM v$parameter WHERE name = 'db_block_size'")
            row = cur.fetchone()
            block_size = int(row[0]) if row and row[0] else DEFAULT_BLOCK_SIZE
        except oracledb.DatabaseError:
            pass
        ids = [r["sql_id"] for r in rows]
        if ids:  # one scan of v$sqlarea for just the rows we return, not a lookup per candidate
            binds = {f"id{i}": sid for i, sid in enumerate(ids)}
            placeholders = ", ".join(f":{k}" for k in binds)
            cur.execute("SELECT sql_id, MIN(parsing_schema_name) FROM v$sqlarea "
                        f"WHERE sql_id IN ({placeholders}) GROUP BY sql_id", binds)
            schemas = {sid: name for sid, name in cur.fetchall()}
    return TopSql(source="v$sqlstats", available=True, order_by=order_by,  # type: ignore[arg-type]
                  statements=statements_from_rows(rows, block_size, schemas))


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

    def top_sql(self, order_by: str, limit: int, min_calls: int, include_monitoring: bool,
                database: str | None) -> TopSql:
        with self._connect() as conn:
            return fetch_top_sql(conn, order_by, limit, min_calls, include_monitoring, database)

    def kill(self, session_id: str, mode: str) -> str:
        sid_s, serial_s = session_id.split(",")
        sid, serial = int(sid_s), int(serial_s)  # ints only: safe to inline in DDL
        # Oracle has no per-statement cancel via SQL; both modes end the session.
        stmt = f"ALTER SYSTEM KILL SESSION '{sid},{serial}' IMMEDIATE"
        with self._connect() as conn, conn.cursor() as cur:
            cur.execute(stmt)
        return stmt
