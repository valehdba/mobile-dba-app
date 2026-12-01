#!/usr/bin/env python3
"""Self-contained demo: a throwaway PostgreSQL primary + standby with realistic trouble, for the iPhone app (or Simulator).

You get, all on localhost (trust auth: the app's password field must not be empty, but any text works):
  * a lock pile-up: orders-api holds a lock; nightly-etl, billing-worker and metabase queue behind it
  * a CPU-bound dashboard query, a sleeping compaction job, and a forgotten idle-in-transaction session
  * replication lag (standby replay paused, ~270 MB of WAL behind) and an inactive replication slot
  * pg_stat_statements with a small workload: point lookups, updates, a reporting aggregate and a spilling sort

Add the two printed servers in the app (Settings > Add database): user postgres, database postgres, TLS off. Uses local
PostgreSQL 14+ binaries, a temp directory, 127.0.0.1 only. Ctrl-C stops and deletes everything. Nothing touches any real server.

Usage: python scripts/demo_lab.py [--pg-bin DIR] [--ready-file PATH] [--dry-run]
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import tempfile
import threading
from pathlib import Path

import pileup_common as common
from pileup_common import log, wait_until

import psycopg  # noqa: E402
from psycopg.types.numeric import Int4  # noqa: E402

import lab_common as rl  # noqa: E402

BACKEND = Path(__file__).resolve().parents[1]
CLASSID = 4242
OPTS = "-c lock_timeout=0"
PRELOAD = "-c shared_preload_libraries=pg_stat_statements"  # needed for the Top SQL screen


def connect_as(cluster: rl.Cluster, user: str, app: str) -> psycopg.Connection:
    return psycopg.connect(host="127.0.0.1", port=cluster.port, user=user, dbname="postgres", autocommit=True,
                           application_name=app, connect_timeout=5, options=OPTS)


class Activity:
    """Long-lived sessions that make the primary look busy and in trouble."""

    def __init__(self, primary: rl.Cluster) -> None:
        self.primary = primary
        self.conns: list[psycopg.Connection] = []
        self.threads: list[threading.Thread] = []

    def _open(self, user: str, app: str) -> psycopg.Connection:
        c = connect_as(self.primary, user, app)
        self.conns.append(c)
        return c

    def _background(self, conn: psycopg.Connection, sql: str, *params: object) -> None:
        def work() -> None:
            try:
                conn.execute(sql, params)  # blocks (lock wait / sleep / CPU) until cleanup closes it
            except psycopg.Error:
                pass

        t = threading.Thread(target=work, daemon=True)
        t.start()
        self.threads.append(t)

    def _wait_blocked(self, conn: psycopg.Connection, monitor: psycopg.Connection, what: str) -> None:
        pid = conn.info.backend_pid
        wait_until(lambda: monitor.execute("SELECT cardinality(pg_blocking_pids(%s))", (pid,)).fetchone()[0] > 0, 15, what)

    def start(self) -> None:
        su = psycopg.connect(host="127.0.0.1", port=self.primary.port, user="postgres", dbname="postgres", autocommit=True)
        for role in ("app_orders", "etl_job", "reporting", "billing_worker"):
            su.execute(f"CREATE ROLE {role} LOGIN")

        # lock pile-up:  orders-api -> nightly-etl -> metabase ;  orders-api -> billing-worker
        holder = self._open("app_orders", "orders-api")
        holder.execute("SELECT pg_advisory_lock(%s, 1)", (CLASSID,))
        etl = self._open("etl_job", "nightly-etl")
        etl.execute("SELECT pg_advisory_lock(%s, 2)", (CLASSID,))
        self._background(etl, "/* nightly export: orders to warehouse */ SELECT pg_advisory_lock(%s, 1)", CLASSID)
        self._wait_blocked(etl, su, "nightly-etl to block")
        meta = self._open("reporting", "metabase")
        self._background(meta, "/* weekly revenue report */ SELECT pg_advisory_lock(%s, 2)", CLASSID)
        self._wait_blocked(meta, su, "metabase to block")
        bill = self._open("billing_worker", "billing-worker")
        self._background(bill, "/* settle pending invoices */ SELECT pg_advisory_lock(%s, 1)", CLASSID)
        self._wait_blocked(bill, su, "billing-worker to block")

        # other trouble: a CPU hog, a sleeper, and a forgotten open transaction
        self._background(self._open("reporting", "metabase"),
                         "/* revenue dashboard */ SELECT count(*) FROM generate_series(1, 5000000000)")
        self._background(self._open("etl_job", "nightly-etl"), "/* compaction */ SELECT pg_sleep(100000)")
        idle = self._open("billing_worker", "billing-worker")
        idle.execute("BEGIN")
        idle.execute("SELECT txid_current()")
        su.close()

    def stop(self) -> None:
        for c in self.conns:
            try:
                c.close()
            except psycopg.Error:
                pass
        for t in self.threads:
            t.join(timeout=5)


def seed_replication(primary: rl.Cluster, standby: rl.Cluster) -> None:
    p = psycopg.connect(host="127.0.0.1", port=primary.port, user="postgres", dbname="postgres", autocommit=True)
    s = psycopg.connect(host="127.0.0.1", port=standby.port, user="postgres", dbname="postgres", autocommit=True)
    p.execute("SELECT pg_create_physical_replication_slot('analytics_old', true)")  # nobody will ever consume this
    s.execute("SELECT pg_wal_replay_pause()")  # the standby keeps receiving but stops applying
    p.execute("CREATE TABLE orders_archive AS SELECT g AS id, repeat('x', 200) AS payload FROM generate_series(1, 1000000) g")
    p.close()
    s.close()


def seed_workload(primary: rl.Cluster) -> None:
    """Statements for the Top SQL screen: lookups (many calls), updates (WAL), a report (time), a sort (temp spill)."""
    su = psycopg.connect(host="127.0.0.1", port=primary.port, user="postgres", dbname="postgres", autocommit=True)
    su.execute("CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
    su.execute("CREATE INDEX ON orders_archive (id)")
    su.execute("GRANT SELECT, UPDATE ON orders_archive TO app_orders, etl_job, reporting")
    su.execute("SELECT pg_stat_statements_reset()")  # start the statistics clean
    su.close()

    # Int4(...) pins the parameter type: psycopg would otherwise send small ints as int2 and larger ones as int4, and
    # pg_stat_statements (correctly) keeps those as separate entries with identical text, which looks like duplicates.
    orders = connect_as(primary, "app_orders", "orders-api")
    for i in range(600):
        orders.execute("SELECT id, payload FROM orders_archive WHERE id = %s", (Int4(i * 1500 + 1),))
    for i in range(5):
        orders.execute("UPDATE orders_archive SET payload = repeat('y', 200) WHERE id BETWEEN %s AND %s",
                       (Int4(i * 10000 + 1), Int4(i * 10000 + 2000)))
    reporting = connect_as(primary, "reporting", "metabase")
    for _ in range(4):
        reporting.execute("SELECT id % 100 AS bucket, count(*), max(length(payload)) FROM orders_archive "
                          "GROUP BY 1 ORDER BY 1").fetchall()
    etl = connect_as(primary, "etl_job", "nightly-etl")
    etl.execute("SET work_mem = '1MB'")
    for _ in range(2):
        etl.execute("SELECT id, payload FROM orders_archive ORDER BY payload, id LIMIT 200000").fetchall()
    for c in (orders, reporting, etl):
        c.close()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pg-bin", help="directory with initdb, pg_ctl, pg_basebackup (default: auto-detect)")
    ap.add_argument("--ready-file", help="write {host, primary_port, standby_port, user, database} here once everything is up")
    ap.add_argument("--dry-run", action="store_true", help="show the plan; create nothing")
    args = ap.parse_args(argv)

    pg_bin = rl.find_pg_bin(args.pg_bin)
    if pg_bin is None:
        log("PostgreSQL binaries not found. Install PostgreSQL 14+ or pass --pg-bin DIR (or set PG_BIN).")
        return 2
    log(f"Using {rl.run([pg_bin / 'initdb', '--version']).strip()} from {pg_bin}")
    log("Plan: temp dir, a primary and a standby on random 127.0.0.1 ports, activity and ~270 MB of scratch WAL.")
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0

    tmp = Path(tempfile.mkdtemp(prefix="mobile-dba-demo-"))
    primary = rl.Cluster(pg_bin, tmp / "primary", rl.free_port(), tmp / "primary.log")
    standby = rl.Cluster(pg_bin, tmp / "standby", rl.free_port(), tmp / "standby.log")
    activity: Activity | None = None
    stop = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    try:
        rl.run([pg_bin / "initdb", "-D", primary.dir, "-A", "trust", "-U", "postgres"])
        primary.start(PRELOAD)
        rl.run([pg_bin / "pg_basebackup", "-h", "127.0.0.1", "-p", primary.port, "-U", "postgres", "-D", standby.dir,
                "-R", "-C", "-S", "replica_1_slot", "-X", "stream", "--checkpoint=fast"])
        standby.start(f"-c cluster_name=replica-1 {PRELOAD}")  # shows up as the standby's name on the primary
        log(f"primary :{primary.port}, standby :{standby.port}")

        activity = Activity(primary)
        activity.start()
        seed_replication(primary, standby)
        seed_workload(primary)

        if args.ready_file:
            fd = os.open(args.ready_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"host": "127.0.0.1", "primary_port": primary.port, "standby_port": standby.port,
                           "user": "postgres", "database": "postgres"}, f)
        log("")
        log("Demo is up. In the app: Settings > Add database, PostgreSQL, user postgres, database postgres, TLS off, any password:")
        log(f"  Demo primary : 127.0.0.1  port {primary.port}   (turn on 'Allow cancel / terminate' to try it)")
        log(f"  Demo standby : 127.0.0.1  port {standby.port}")
        log("Ctrl-C to stop and clean up.")
        stop.wait()
        return 0
    except (RuntimeError, OSError, psycopg.Error, common.Failure) as exc:
        log(f"Demo setup failed: {exc}")
        return 2
    finally:
        log("Cleaning up ...")
        if activity is not None:
            activity.stop()
        standby.stop("immediate")
        primary.stop("immediate")
        if tmp.name.startswith("mobile-dba-demo-"):  # only ever delete the directory we created
            shutil.rmtree(tmp, ignore_errors=True)
        log("Done.")


if __name__ == "__main__":
    raise SystemExit(main())
