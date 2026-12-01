#!/usr/bin/env python3
"""Verify the Top SQL view against a real PostgreSQL with pg_stat_statements.

Builds a throwaway cluster (temp dir, 127.0.0.1 only, random port, trust auth; deleted afterwards) from local
PostgreSQL 14+ binaries and checks the gateway's real SQL (app.db.postgres.fetch_top_sql) in three phases:

  1. SETUP MESSAGES  extension missing -> "CREATE EXTENSION ..."; installed but not preloaded -> "shared_preload_libraries"
  2. WORKLOAD        a workload with known counts, then every ordering, the filters, percentages, truncation of nothing
                     unexpected, and the monitoring-noise filter
  3. SAFETY          a role without pg_read_all_stats sees "<insufficient privilege>" (flagged), then does with the grant;
                     an injection attempt through order_by or database is rejected / inert

Usage:  python scripts/top_sql_lab.py [--pg-bin DIR] [--dry-run]
Exit codes: 0 pass, 1 a check failed, 2 setup problem.
"""
from __future__ import annotations

import argparse
import shutil
import tempfile
from pathlib import Path

import pileup_common as common
from pileup_common import Failure, log

import psycopg  # noqa: E402
from psycopg.rows import dict_row  # noqa: E402

import replication_lab as rl  # noqa: E402
from app.db.base import UnsupportedOrder  # noqa: E402
from app.db.postgres import ORDER_EXPR, fetch_top_sql  # noqa: E402

PRELOAD = "-c shared_preload_libraries=pg_stat_statements"
FIELD = {"total_time": "total_ms", "mean_time": "mean_ms", "calls": "calls", "rows": "rows",
         "reads": "shared_read_bytes", "gets": "logical_reads", "temp": "temp_bytes", "wal": "wal_bytes"}
results: list[tuple[str, bool]] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    log(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not ok else ""))
    results.append((name, ok))


def connect_as(cluster: rl.Cluster, user: str) -> psycopg.Connection:
    return psycopg.connect(host="127.0.0.1", port=cluster.port, user=user, dbname="postgres", autocommit=True,
                           row_factory=dict_row, connect_timeout=5, prepare_threshold=None)


def top(conn: psycopg.Connection, order: str = "total_time", limit: int = 100, min_calls: int = 1,
        monitoring: bool = False, database: str | None = None):
    return fetch_top_sql(conn, order, limit, min_calls, monitoring, database)


def scenario(cluster: rl.Cluster) -> None:
    su = cluster.connect()

    log("1. SETUP MESSAGES")
    r = top(su)
    check("no extension: unavailable, says CREATE EXTENSION",
          not r.available and "CREATE EXTENSION pg_stat_statements" in (r.reason or "") and r.statements == [], str(r.reason))
    su.execute("CREATE EXTENSION pg_stat_statements")  # allowed without preload; querying the view is not
    r = top(su)
    check("installed but not preloaded: unavailable, says shared_preload_libraries",
          not r.available and "shared_preload_libraries" in (r.reason or ""), str(r.reason))

    su.close()
    cluster.stop("fast")
    cluster.start(PRELOAD)
    su = cluster.connect()
    r = top(su)
    check("after restart with the library preloaded: available", r.available and r.reason is None, str(r.reason))

    log("2. WORKLOAD with known counts")
    su.execute("CREATE ROLE lab_app LOGIN")
    su.execute("CREATE ROLE lab_viewer LOGIN")
    su.execute("CREATE TABLE lab_orders AS SELECT g AS id, (g % 100) AS customer, repeat('x', 50) AS pad "
               "FROM generate_series(1, 200000) g")
    su.execute("CREATE INDEX ON lab_orders (id)")
    su.execute("GRANT ALL ON lab_orders TO lab_app")
    su.execute("VACUUM (FREEZE, ANALYZE) lab_orders")  # settle hint bits so they do not add WAL to the workload
    su.execute("SELECT pg_stat_statements_reset()")

    app = connect_as(cluster, "lab_app")
    for i in range(400):
        app.execute("SELECT id FROM lab_orders WHERE id = %s", (i + 1,))  # 400 cheap indexed lookups
    for _ in range(4):
        app.execute("SELECT pg_sleep(0.5)")  # 4 slow calls: ~2 s total, ~500 ms each
    for _ in range(3):
        app.execute("SELECT id FROM lab_orders").fetchall()  # 3 x 200,000 rows
    app.execute("SET work_mem = '64kB'")
    for _ in range(2):
        app.execute("SELECT customer, pad FROM lab_orders ORDER BY pad, id").fetchall()  # sorts that spill to temp files
    app.execute("RESET work_mem")
    for _ in range(2):
        app.execute("UPDATE lab_orders SET customer = customer + 1 WHERE id <= 5000")  # WAL
    for _ in range(3):
        app.execute("SELECT count(*) FROM pg_stat_activity").fetchall()  # monitoring noise
    app.close()

    r = top(su)
    first = r.statements[0] if r.statements else None
    check("total_time: slowest overall is the pg_sleep query, 4 calls, ~500 ms each, run by lab_app on postgres",
          first is not None and "pg_sleep" in first.query and first.calls == 4 and first.mean_ms >= 450
          and first.max_ms >= first.mean_ms and first.user == "lab_app" and first.database == "postgres",
          str(first))
    check("total_time: pg_sleep dominates the recorded time (> 50 %), shares add up to <= 100 %",
          first is not None and first.pct_of_total_time > 50 and sum(s.pct_of_total_time for s in r.statements) <= 100.01,
          f"{first.pct_of_total_time if first else None} / {sum(s.pct_of_total_time for s in r.statements):.2f}")
    check("statistics age is reported and nothing was evicted",
          r.stats_since_seconds is not None and 0 <= r.stats_since_seconds < 300 and r.evicted == 0,
          f"{r.stats_since_seconds} {r.evicted}")
    check("not flagged as limited visibility for a superuser", r.limited_visibility is False)

    for order in ORDER_EXPR:  # every ordering returns rows sorted descending by its own metric
        rows = top(su, order).statements
        vals = [getattr(s, FIELD[order]) for s in rows]
        check(f"order_by={order}: {len(rows)} rows, sorted descending", bool(rows) and vals == sorted(vals, reverse=True),
              str(vals[:6]))

    s = top(su, "calls").statements[0]
    check("calls: most-called is the indexed lookup, exactly 400 calls, 1 row per call, normalized to $1",
          "lab_orders WHERE id = $1" in s.query and s.calls == 400 and abs(s.rows_per_call - 1) < 1e-9, str(s))
    check("calls: cache hit rate is a sane percentage", s.cache_hit_pct is None or 0 <= s.cache_hit_pct <= 100, str(s.cache_hit_pct))
    s = top(su, "rows").statements[0]
    check("rows: top is SELECT id FROM lab_orders, 600,000 rows total, 200,000 per call",
          s.query == "SELECT id FROM lab_orders" and s.rows == 600000 and s.rows_per_call == 200000, str(s))
    s = top(su, "temp").statements[0]
    check("temp: top is the ORDER BY that spilled, with temp bytes > 0",
          "ORDER BY pad" in s.query and s.temp_bytes > 0, str(s))
    others = [x for x in top(su, "temp").statements if "ORDER BY pad" not in x.query]
    check("temp: no other statement spilled", all(x.temp_bytes == 0 for x in others), str([x.temp_bytes for x in others][:5]))
    s = top(su, "wal").statements[0]
    check("wal: top is the UPDATE, with WAL bytes > 0", s.query.startswith("UPDATE lab_orders") and s.wal_bytes > 0, str(s))
    s = top(su, "mean_time").statements[0]
    check("mean_time: slowest per call is pg_sleep", "pg_sleep" in s.query, s.query)
    s = top(su, "gets").statements[0]
    check("gets: top logical reader scans the table (hit + read blocks), and the field is populated",
          "lab_orders" in s.query and (s.logical_reads or 0) > 1000, str(s))
    for oracle_only in ("cpu",):
        try:
            top(su, oracle_only)
            rejected = False
        except UnsupportedOrder:
            rejected = True
        check(f"order_by={oracle_only} is a clean 'unsupported' error on PostgreSQL, not SQL", rejected)

    check("limit=2 returns exactly 2", len(top(su, limit=2).statements) == 2)
    mc = top(su, min_calls=100).statements
    check("min_calls=100 keeps only the 400-call lookup", len(mc) == 1 and mc[0].calls == 400, str([x.calls for x in mc]))
    check("database filter: 'postgres' has statements, a missing database has none",
          len(top(su, database="postgres").statements) > 0 and top(su, database="no_such_db").statements == [])

    default = top(su).statements
    check("monitoring queries are hidden by default", not any("pg_stat_activity" in x.query for x in default))
    shown = top(su, monitoring=True).statements
    check("...and shown with include_monitoring", any("pg_stat_activity" in x.query for x in shown))

    log("3. SAFETY")
    viewer = connect_as(cluster, "lab_viewer")
    r = top(viewer, monitoring=True)
    check("a role without pg_read_all_stats is flagged limited_visibility and sees '<insufficient privilege>'",
          r.limited_visibility and any(x.query == "<insufficient privilege>" for x in r.statements), str(r.limited_visibility))
    viewer.close()
    su.execute("GRANT pg_read_all_stats TO lab_viewer")
    viewer = connect_as(cluster, "lab_viewer")
    r = top(viewer)
    check("after GRANT pg_read_all_stats: full query text, no longer limited",
          not r.limited_visibility and any("pg_sleep" in x.query for x in r.statements), str(r.limited_visibility))
    viewer.close()

    try:
        fetch_top_sql(su, "total_time; DROP TABLE lab_orders", 10, 1, False, None)
        rejected = False
    except KeyError:
        rejected = True
    r = fetch_top_sql(su, "total_time", 10, 1, False, "x'; DROP TABLE lab_orders; --")
    still_there = su.execute("SELECT count(*) AS n FROM lab_orders").fetchone()["n"] == 200000
    check("injection through order_by is rejected and through database is inert; the table is intact",
          rejected and r.statements == [] and still_there, f"rejected={rejected} rows={len(r.statements)} intact={still_there}")
    su.close()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pg-bin", help="directory with initdb and pg_ctl (default: auto-detect)")
    ap.add_argument("--dry-run", action="store_true", help="show the plan; create nothing")
    args = ap.parse_args(argv)

    pg_bin = rl.find_pg_bin(args.pg_bin)
    if pg_bin is None:
        log("PostgreSQL binaries not found. Install PostgreSQL 14+ or pass --pg-bin DIR (or set PG_BIN).")
        return 2
    log(f"Using {rl.run([pg_bin / 'initdb', '--version']).strip()} from {pg_bin}")
    log("Plan: temp cluster on a random 127.0.0.1 port; a ~14 MB scratch table; everything deleted at the end.")
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0

    tmp = Path(tempfile.mkdtemp(prefix="mobile-dba-topsql-"))
    cluster = rl.Cluster(pg_bin, tmp / "data", rl.free_port(), tmp / "pg.log")
    code = 0
    try:
        rl.run([pg_bin / "initdb", "-D", cluster.dir, "-A", "trust", "-U", "postgres"])
        cluster.start()
        scenario(cluster)
    except (RuntimeError, OSError) as exc:
        log(f"Setup problem: {exc}")
        code = 2
    except (Failure, psycopg.Error) as exc:
        log(f"  FAIL  {exc}")
        results.append(("scenario completed", False))
    finally:
        cluster.stop("immediate")
        if tmp.name.startswith("mobile-dba-topsql-"):  # only ever delete the directory we created
            shutil.rmtree(tmp, ignore_errors=True)
        log("Cleaned up the throwaway cluster.")

    failed = [n for n, ok in results if not ok]
    if code:
        return code
    if failed:
        log(f"FAILED: {len(failed)} of {len(results)} checks")
        return 1
    log(f"ALL {len(results)} CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
