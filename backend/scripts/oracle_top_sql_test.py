#!/usr/bin/env python3
"""Verify the Oracle Top SQL view (v$sqlstats) against a real Oracle database. Use a test database.

Runs a workload with known counts as an application schema, then checks the gateway's real query
(app.db.oracle.fetch_top_sql) from a separate monitoring user:

  * 400 indexed lookups, 5 CPU-bound queries, 3 x 100,000-row scans, 2 sleeps (see the note on idle waits below)
  * every ordering, limit / min_calls, units (microseconds -> ms), percentages, parsing schema, block-size bytes
  * monitoring and dictionary-schema (SYS ...) filtering, and the missing-privilege message with a real ORA-00942
  * an injection attempt through order_by never reaches SQL

Note: Oracle's ELAPSED_TIME is database time. Idle-class waits such as DBMS_SESSION.SLEEP are NOT counted (a 1 s sleep
shows ~1 ms), which is why the time rankings here use CPU-bound work and the sleep is checked as documentation.

Creates ONE scratch table in the application schema (name includes a run id) and drops that same table at the end.
That is why it asks for confirmation (--yes), and --dry-run shows the plan without touching anything.

Environment (never arguments, so nothing lands in `ps` or shell history):
    ORACLE_DSN                          host:1521/service
    ORACLE_USER / ORACLE_PASSWORD       the monitoring user: SELECT on v_$sqlstats, v_$sqlarea, v_$parameter (gateway role)
    ORACLE_APP_USER / ORACLE_APP_PASSWORD   an application schema with CREATE SESSION, CREATE TABLE and a quota
    ORACLE_MIN_USER / ORACLE_MIN_PASSWORD   optional: a user WITHOUT those grants, to check the grant message

Exit codes: 0 pass, 1 a check failed, 2 setup problem. PostgreSQL twin: top_sql_lab.py.
"""
from __future__ import annotations

import argparse
import os
import secrets
import sys
import time

import pileup_common as common
from pileup_common import log

import oracledb  # noqa: E402

from app.db.base import UnsupportedOrder  # noqa: E402
from app.db.oracle import GRANT_HINT, ORDER_EXPR, SYSTEM_SCHEMAS, fetch_top_sql  # noqa: E402

FIELD = {"total_time": "total_ms", "mean_time": "mean_ms", "calls": "calls", "rows": "rows",
         "reads": "shared_read_bytes", "gets": "logical_reads", "cpu": "cpu_ms"}
results: list[tuple[str, bool]] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    log(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not ok else ""))
    results.append((name, ok))


def env(*names: str) -> list[str]:
    return [os.environ.get(n, "") for n in names]


def connect(user_var: str, pw_var: str) -> oracledb.Connection:
    return oracledb.connect(user=os.environ[user_var], password=os.environ[pw_var], dsn=os.environ["ORACLE_DSN"],
                            tcp_connect_timeout=5)


def scenario(table: str) -> None:
    tag = table.rsplit("_", 1)[1]  # per-run id: v$sqlstats keeps statistics between runs, so every statement is unique to this run
    mon = connect("ORACLE_USER", "ORACLE_PASSWORD")
    app = connect("ORACLE_APP_USER", "ORACLE_APP_PASSWORD")
    app_schema = os.environ["ORACLE_APP_USER"].upper()
    cur = app.cursor()
    created = False
    try:
        log("1. WORKLOAD with known counts")
        cur.execute(f"CREATE TABLE {table} AS SELECT LEVEL AS id, MOD(LEVEL, 100) AS customer, RPAD('x', 50, 'x') AS pad "
                    "FROM dual CONNECT BY LEVEL <= 100000")
        created = True
        cur.execute(f"CREATE INDEX {table}_ix ON {table} (id)")
        cur.execute(f"BEGIN DBMS_STATS.GATHER_TABLE_STATS(USER, '{table}'); END;")
        for i in range(400):
            cur.execute(f"SELECT /* lab_fast {tag} */ id FROM {table} WHERE id = :1", [i + 1])
            cur.fetchall()
        for _ in range(2):
            cur.execute(f"BEGIN /* lab_sleep {tag} */ DBMS_SESSION.SLEEP(1.0); END;")  # idle wait: not database time
        for _ in range(3):
            cur.execute(f"SELECT /* lab_rows {tag} */ id FROM {table}")
            cur.fetchall()  # 100,000 rows each
        for _ in range(5):
            cur.execute(f"SELECT /* lab_cpu {tag} */ COUNT(*) FROM (SELECT LEVEL AS l FROM dual CONNECT BY LEVEL <= 2000000)")
            cur.fetchall()
        mc = mon.cursor()
        for _ in range(3):
            mc.execute("SELECT COUNT(*) FROM v$session")  # monitoring noise from the gateway-style user
            mc.fetchall()
        time.sleep(1)

        def top(order="total_time", limit=100, min_calls=1, monitoring=False, conn=mon):
            return fetch_top_sql(conn, order, limit, min_calls, monitoring)

        def mine(order="total_time", **kw):
            """This run's statements only, in the gateway's order. Earlier runs' statistics are still in the pool."""
            return [s for s in top(order, **kw).statements if tag in s.query]

        r = top()
        by = {k: next((s for s in r.statements if f"/* lab_{k} {tag} */" in s.query), None)
              for k in ("fast", "sleep", "rows", "cpu")}
        check("available, source is v$sqlstats", r.available and r.source == "v$sqlstats" and r.reason is None, str(r.reason))
        check("all four workload statements are visible to the monitoring user", all(by.values()), str(by))
        fast, sleep, rows_s, cpu_s = by["fast"], by["sleep"], by["rows"], by["cpu"]

        check("total_time: costliest overall is the CPU-bound query, 5 calls, mean = total / 5, mostly CPU",
              mine()[0].queryid == cpu_s.queryid and cpu_s.calls == 5 and abs(cpu_s.mean_ms - cpu_s.total_ms / 5) < 1e-6
              and (cpu_s.cpu_ms or 0) >= 0.5 * cpu_s.total_ms and cpu_s.total_ms > 100, str(cpu_s))
        check("it is attributed to the application schema (parsing schema looked up from v$sqlarea)",
              cpu_s.user == app_schema, str(cpu_s.user))
        check("pct_of_total_time: a visible share, and the shares sum to <= 100",
              cpu_s.pct_of_total_time > 1 and sum(s.pct_of_total_time for s in r.statements) <= 100.01,
              f"{cpu_s.pct_of_total_time:.2f} / {sum(s.pct_of_total_time for s in r.statements):.2f}")
        check("DOCUMENTED SEMANTICS: 2 x 1 s of DBMS_SESSION.SLEEP add < 100 ms of elapsed time (idle waits are not database time)",
              sleep.calls == 2 and sleep.total_ms < 100, f"{sleep.total_ms} ms")
        check("fast lookup: exactly 400 executions, 1 row per call, bind variable kept as :1",
              fast.calls == 400 and abs(fast.rows_per_call - 1) < 1e-9 and ":1" in fast.query, str(fast))
        check("rows scan: 3 executions, 300,000 rows total, 100,000 per call",
              rows_s.calls == 3 and rows_s.rows == 300000 and rows_s.rows_per_call == 100000, str(rows_s))
        check("cache hit is a sane percentage; read bytes are whole database blocks",
              rows_s.cache_hit_pct is not None and 0 <= rows_s.cache_hit_pct <= 100
              and (rows_s.shared_read_bytes or 0) % 2048 == 0, f"{rows_s.cache_hit_pct} {rows_s.shared_read_bytes}")
        check("fields Oracle cannot provide are absent, not zero",
              all(s.max_ms is None and s.stddev_ms is None and s.temp_bytes is None and s.wal_bytes is None
                  for s in r.statements))

        for order in ORDER_EXPR:  # every ordering is sorted descending by its own metric
            vals_stmts = top(order).statements
            vals = [getattr(s, FIELD[order]) or 0 for s in vals_stmts]
            check(f"order_by={order}: {len(vals)} rows, sorted descending", bool(vals) and vals == sorted(vals, reverse=True),
                  str(vals[:5]))
        check("calls: of this run's statements the lookup is executed most (400)", mine("calls")[0].queryid == fast.queryid)
        check("rows: the 100,000-row scan returns the most", mine("rows")[0].queryid == rows_s.queryid)
        check("cpu: the CPU-bound query uses the most CPU, and mostly CPU", mine("cpu")[0].queryid == cpu_s.queryid
              and (cpu_s.cpu_ms or 0) >= 0.5 * cpu_s.total_ms, str(cpu_s))
        check("mean_time: slowest per call is the CPU-bound query", mine("mean_time")[0].queryid == cpu_s.queryid)
        check("gets: top logical reader is a table scan or the lookups, with logical reads populated",
              (top("gets").statements[0].logical_reads or 0) > 1000, str(top("gets").statements[0].logical_reads))
        check("limit=2 returns exactly 2", len(top(limit=2).statements) == 2)
        big = top(min_calls=100).statements
        check("min_calls=100 returns only statements with >= 100 executions, and this run's lookup is among them",
              all(s.calls >= 100 for s in big) and any(s.queryid == fast.queryid for s in big) and [s.calls for s in mine(min_calls=100)] == [400],
              str([s.calls for s in big]))

        ALL = 100000  # the filters are about what is returned at all, so scan the whole result, not the top 100
        check("monitoring queries hidden by default",
              not any("v$session" in s.query.lower() for s in top(limit=ALL).statements))
        shown = top(monitoring=True, limit=ALL)
        check("...shown with include_monitoring, together with dictionary (SYS) recursive SQL",
              any("v$session" in s.query.lower() for s in shown.statements)
              and any((s.user or "") in SYSTEM_SCHEMAS for s in shown.statements),
              str(sorted({s.user for s in shown.statements if s.user})[:6]))
        check("dictionary schemas hidden by default",
              not any((s.user or "") in SYSTEM_SCHEMAS for s in top(limit=ALL).statements))

        log("2. SAFETY")
        for unsupported in ("temp", "wal"):
            try:
                top(unsupported)
                ok = False
            except UnsupportedOrder:
                ok = True
            check(f"order_by={unsupported} is a clean 'unsupported' error on Oracle", ok)
        try:
            fetch_top_sql(mon, "total_time; DROP TABLE x", 5, 1, False)
            ok = False
        except KeyError:
            ok = True
        check("injection through order_by is rejected before any SQL runs", ok)

        if all(env("ORACLE_MIN_USER", "ORACLE_MIN_PASSWORD")):
            lowly = connect("ORACLE_MIN_USER", "ORACLE_MIN_PASSWORD")
            r = top(conn=lowly)
            check("a user without the grants gets the setup message (real ORA-00942), not an error",
                  not r.available and r.reason == GRANT_HINT and r.statements == [], str(r.reason))
            lowly.close()
        else:
            log("  (skipped: set ORACLE_MIN_USER / ORACLE_MIN_PASSWORD to check the missing-grant message)")
    finally:
        if created:  # only ever the scratch table this run created
            try:
                cur.execute(f"DROP TABLE {table} PURGE")
            except oracledb.Error as exc:
                log(f"  could not drop {table}: {exc}")
        app.close()
        mon.close()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="show the plan; create nothing")
    ap.add_argument("--yes", action="store_true", help="skip the confirmation prompt (needed when not on a TTY)")
    args = ap.parse_args(argv)

    need = ("ORACLE_DSN", "ORACLE_USER", "ORACLE_PASSWORD", "ORACLE_APP_USER", "ORACLE_APP_PASSWORD")
    missing = [n for n in need if not os.environ.get(n)]
    if missing:
        log(f"Set {', '.join(missing)} (credentials come from the environment, never from arguments).")
        return 2
    table = f"LAB_TOPSQL_{secrets.token_hex(3).upper()}"
    try:
        probe = connect("ORACLE_USER", "ORACLE_PASSWORD")
        version = probe.version
        probe.close()
    except oracledb.Error as exc:
        log(f"Cannot connect as the monitoring user: {exc}")
        return 2
    log(f"Server: Oracle {version}; monitoring user {os.environ['ORACLE_USER']}, workload schema {os.environ['ORACLE_APP_USER']}")
    log(f"Plan: create scratch table {table} (100,000 rows) in the workload schema, run ~415 statements (about 2 s of CPU work),")
    log("      check the Top SQL view, then DROP that same table. No other object is touched.")
    stop = common.confirm_or_stop(args, "Run against this database?")
    if stop is not None:
        return stop

    try:
        scenario(table)
    except oracledb.Error as exc:
        log(f"  FAIL  Oracle error: {exc}")
        results.append(("scenario completed", False))
    failed = [n for n, ok in results if not ok]
    if failed:
        log(f"FAILED: {len(failed)} of {len(results)} checks")
        return 1
    log(f"ALL {len(results)} CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
