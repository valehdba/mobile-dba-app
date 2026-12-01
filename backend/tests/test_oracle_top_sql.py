"""Oracle Top SQL without an Oracle server: the pure row mapping, and the fetch flow against a fake connection."""
from types import SimpleNamespace

import oracledb
import pytest

from app.db import oracle
from app.db.base import UnsupportedOrder
from app.db.oracle import GRANT_HINT, fetch_top_sql, statements_from_rows


def row(sql_id="a1", text="SELECT 1 FROM dual", execs=10, elapsed=5_000_000, cpu=2_000_000, gets=1000, reads=100,
        rows_n=500, share=0.25):
    return {"sql_id": sql_id, "sql_text": text, "executions": execs, "elapsed_time": elapsed, "cpu_time": cpu,
            "buffer_gets": gets, "disk_reads": reads, "rows_processed": rows_n, "elapsed_share": share}


def test_mapping_units_and_derived_values():
    (s,) = statements_from_rows([row()], block_size=8192, schemas={"a1": "APP"})
    assert (s.queryid, s.user, s.calls) == ("a1", "APP", 10)
    assert (s.total_ms, s.mean_ms, s.cpu_ms) == (5000.0, 500.0, 2000.0)  # microseconds -> milliseconds
    assert (s.rows, s.rows_per_call, s.pct_of_total_time) == (500, 50.0, 25.0)
    assert s.cache_hit_pct == 90.0  # 100 * (1 - 100 / 1000)
    assert (s.shared_read_bytes, s.logical_reads) == (100 * 8192, 1000)
    assert (s.max_ms, s.stddev_ms, s.temp_bytes, s.wal_bytes, s.database) == (None, None, None, None, None)


def test_mapping_edge_cases():
    never_finished = row(execs=0, elapsed=3_000_000)
    assert statements_from_rows([never_finished], 8192, {})[0].mean_ms == 3000.0  # no division by zero
    assert statements_from_rows([never_finished], 8192, {})[0].rows_per_call == 0.0
    assert statements_from_rows([row(gets=0, reads=0)], 8192, {})[0].cache_hit_pct is None
    assert statements_from_rows([row(gets=100, reads=900)], 8192, {})[0].cache_hit_pct == 0.0  # direct reads: clamp
    assert statements_from_rows([row(text=None, cpu=None, share=None)], 8192, {})[0].query == ""
    assert statements_from_rows([row()], 8192, {})[0].user is None  # schema lookup found nothing


class FakeCursor:
    def __init__(self, conn): self.conn = conn
    def __enter__(self): return self
    def __exit__(self, *a): return False

    def execute(self, sql, *args, **binds):
        binds = args[0] if args else binds
        self.conn.calls.append((sql, binds))
        kind = ("main" if "FROM v$sqlstats" in sql else "param" if "v$parameter" in sql else "schemas")
        if kind in self.conn.fail:
            raise self.conn.fail[kind]
        self._kind = kind

    @property
    def description(self):
        return [(c.upper(),) for c in self.conn.rows[0]] if self.conn.rows else [("SQL_ID",)]

    def fetchall(self):
        if self._kind == "main":
            return [tuple(r.values()) for r in self.conn.rows]
        return [(r["sql_id"], self.conn.schema) for r in self.conn.rows]  # schemas query

    def fetchone(self):
        return (self.conn.block_size,)


class FakeConn:
    def __init__(self, rows, block_size=8192, schema="APP", fail=None):
        self.rows, self.block_size, self.schema, self.fail, self.calls = rows, block_size, schema, fail or {}, []
    def cursor(self): return FakeCursor(self)


def ora_error(code):
    return oracledb.DatabaseError(SimpleNamespace(code=code, message=f"ORA-{code:05d}"))


def test_fetch_flow_binds_order_enrichment_and_block_size():
    conn = FakeConn([row("a1"), row("b2", reads=50)], block_size=16384)
    r = fetch_top_sql(conn, "mean_time", 5, 3, False)
    main_sql, binds = conn.calls[0]
    assert "ORDER BY (s.elapsed_time / NULLIF(s.executions, 0)) DESC NULLS LAST" in main_sql
    assert binds == {"min_calls": 3, "include_monitoring": 0, "monitoring_re": oracle.MONITORING_RE, "row_limit": 5}
    assert "'SYS'" in main_sql and "'SYSTEM'" in main_sql  # dictionary schemas filtered by default
    schemas_sql, schema_binds = conn.calls[2]
    assert schema_binds == {"id0": "a1", "id1": "b2"} and ":id0, :id1" in schemas_sql  # only the returned rows
    assert r.source == "v$sqlstats" and r.available and r.order_by == "mean_time"
    assert [s.user for s in r.statements] == ["APP", "APP"]
    assert r.statements[1].shared_read_bytes == 50 * 16384  # block size came from v$parameter


def test_include_monitoring_flag_and_every_supported_order():
    conn = FakeConn([row()])
    fetch_top_sql(conn, "total_time", 5, 1, True)
    assert conn.calls[0][1]["include_monitoring"] == 1
    for order, expr in oracle.ORDER_EXPR.items():
        c = FakeConn([row()])
        fetch_top_sql(c, order, 5, 1, False)
        assert f"ORDER BY {expr} DESC" in c.calls[0][0], order


def test_no_rows_skips_enrichment_and_param_failure_falls_back():
    conn = FakeConn([], fail={"param": ora_error(942)})
    r = fetch_top_sql(conn, "calls", 5, 1, False)
    assert r.available and r.statements == [] and len(conn.calls) == 2  # main + (failed) v$parameter, no schemas query
    c2 = FakeConn([row()], fail={"param": ora_error(942)})
    assert fetch_top_sql(c2, "calls", 5, 1, False).statements[0].shared_read_bytes == 100 * oracle.DEFAULT_BLOCK_SIZE


@pytest.mark.parametrize("code", [942, 1031])
def test_missing_privilege_is_a_setup_message_not_an_error(code):
    r = fetch_top_sql(FakeConn([], fail={"main": ora_error(code)}), "total_time", 5, 1, False)
    assert not r.available and r.reason == GRANT_HINT and "v_$sqlstats" in r.reason and r.statements == []


def test_other_database_errors_propagate():
    with pytest.raises(oracledb.DatabaseError):
        fetch_top_sql(FakeConn([], fail={"main": ora_error(1555)}), "total_time", 5, 1, False)  # snapshot too old


def test_unsupported_and_unknown_orders_never_reach_sql():
    conn = FakeConn([row()])
    for unsupported in ("temp", "wal"):
        with pytest.raises(UnsupportedOrder, match="not available for Oracle"):
            fetch_top_sql(conn, unsupported, 5, 1, False)
    with pytest.raises(KeyError):
        fetch_top_sql(conn, "total_time; DROP TABLE users", 5, 1, False)
    assert conn.calls == []  # nothing was executed


def test_postgres_rejects_oracle_only_orderings_too():
    from app.db.postgres import fetch_top_sql as pg_fetch

    with pytest.raises(UnsupportedOrder, match="not available for PostgreSQL"):
        pg_fetch(None, "cpu", 5, 1, False, None)  # raises before touching the connection
    with pytest.raises(KeyError):
        pg_fetch(None, "bogus", 5, 1, False, None)
