#!/usr/bin/env python3
"""Self-contained demo: a throwaway PostgreSQL primary + standby with realistic trouble, and the gateway on top.

Point the iPhone app (or the Simulator) at the URL and token it prints. You get, all on localhost:
  * a lock pile-up: orders-api holds a lock; nightly-etl, billing-worker and metabase queue behind it
  * a CPU-bound dashboard query, a sleeping compaction job, and a forgotten idle-in-transaction session
  * replication lag (standby replay paused, ~270 MB of WAL behind), an inactive replication slot, and a configured
    standby (replica-2) that never connected, shown as missing
  * pg_stat_statements with a small workload: point lookups, updates, a reporting aggregate and a spilling sort

Two targets are served: "Demo primary" (operator token, kill enabled, so you can try cancel/terminate) and
"Demo standby". Uses local PostgreSQL 14+ binaries, a temp directory, 127.0.0.1 only, trust auth. Ctrl-C stops and
deletes everything. Nothing touches any real server.

Real-phone mode:  --lan makes the gateway reachable from your iPhone on the same network (it listens on all interfaces,
so anyone on that network with the token could use it: the database is a throwaway, but be aware). --push also turns on
alerts for "Demo primary" (blocking >= 30 s, long-running >= 60 s, replication warning; polled every 10 s) and waits for
your phone to register BEFORE creating the trouble, so the pushes arrive while the phone is listening. It needs the APNS_*
environment variables (see README, "Run on a real iPhone").

--require-proof: "Demo primary" refuses a real kill unless an enrolled phone signed it (Face ID on a device); the lab prints
the one-time enrollment code to enter in the app's Settings > Kill approval.

Usage: python scripts/demo_lab.py [--pg-bin DIR] [--gateway-port 18080] [--ready-file PATH] [--lan] [--push] [--dry-run]
"""
from __future__ import annotations

import argparse
import json
import os
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

import pileup_common as common
from pileup_common import log, wait_until

import psycopg  # noqa: E402
import yaml  # noqa: E402
from psycopg.types.numeric import Int4  # noqa: E402

import replication_lab as rl  # noqa: E402
from app.users import hash_token  # noqa: E402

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


def lan_ip() -> str:
    """The address other devices on this network can reach us at (the default-route interface)."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("10.255.255.255", 1))  # no packet is sent; this just picks the outgoing interface
            return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"


def apns_problems() -> list[str]:
    missing = [v for v in ("APNS_KEY_PATH", "APNS_KEY_ID", "APNS_TEAM_ID") if not os.environ.get(v)]
    problems = [f"{v} is not set" for v in missing]
    key = os.environ.get("APNS_KEY_PATH")
    if key and not Path(key).is_file():
        problems.append(f"APNS_KEY_PATH does not point at a file: {key}")
    return problems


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
    ap.add_argument("--gateway-port", type=int, default=18080)
    ap.add_argument("--ready-file", help="write {url, token} here (mode 600) once everything is up")
    ap.add_argument("--lan", action="store_true", help="listen on all interfaces so a phone on this network can connect")
    ap.add_argument("--push", action="store_true",
                    help="enable push alerts and create the trouble only after a phone registers (needs APNS_* env)")
    ap.add_argument("--require-proof", action="store_true",
                    help="'Demo primary' needs a Face ID-signed approval for real kills; prints a one-time enrollment code")
    ap.add_argument("--dry-run", action="store_true", help="show the plan; create nothing")
    args = ap.parse_args(argv)
    if args.push and not args.lan:
        args.lan = True  # a phone cannot reach 127.0.0.1
    if args.push and (problems := apns_problems()):
        log("--push needs the APNs settings: " + "; ".join(problems))
        return 2

    pg_bin = rl.find_pg_bin(args.pg_bin)
    if pg_bin is None:
        log("PostgreSQL binaries not found. Install PostgreSQL 14+ or pass --pg-bin DIR (or set PG_BIN).")
        return 2
    log(f"Using {rl.run([pg_bin / 'initdb', '--version']).strip()} from {pg_bin}")
    log("Plan: temp dir, a primary and a standby on random 127.0.0.1 ports, activity and ~270 MB of scratch WAL,")
    where = f"{lan_ip()}:{args.gateway_port} (ALL interfaces, token-protected)" if args.lan else f"127.0.0.1:{args.gateway_port}"
    log(f"      the gateway on {where}. Ctrl-C stops and deletes everything.")
    if args.push:
        log("      Push mode: the trouble is created only after a phone registers, then alerts arrive within about a minute.")
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0

    tmp = Path(tempfile.mkdtemp(prefix="mobile-dba-demo-"))
    primary = rl.Cluster(pg_bin, tmp / "primary", rl.free_port(), tmp / "primary.log")
    standby = rl.Cluster(pg_bin, tmp / "standby", rl.free_port(), tmp / "standby.log")
    activity: Activity | None = None
    gateway: subprocess.Popen | None = None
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

        def create_trouble() -> None:
            nonlocal activity
            activity = Activity(primary)
            activity.start()
            seed_replication(primary, standby)
            seed_workload(primary)

        if not args.push:
            create_trouble()  # normal mode: everything is already wrong when the app connects

        token = secrets.token_urlsafe(32)
        (tmp / "users.yaml").write_text(yaml.safe_dump({"users": [
            {"name": "demo", "role": "operator", "targets": ["*"], "token_sha256": hash_token(token)}]}))
        enroll_code = None
        if args.require_proof:
            from app.proof import EnrollCodes

            (tmp / "state").mkdir(exist_ok=True)
            enroll_code = EnrollCodes(tmp / "state" / "enroll_codes.json").issue("demo", 900)
        (tmp / "targets.yaml").write_text(yaml.safe_dump({"targets": [
            {"id": "demo-primary", "name": "Demo primary", "kind": "postgres", "host": "127.0.0.1", "port": primary.port,
             "database": "postgres", "user": "postgres", "password_env": "DEMO_PG_PASSWORD", "allow_kill": True,
             "expected_standbys": ["replica-1", "replica-2"], **({"require_kill_proof": True} if args.require_proof else {}),  # replica-2 was "provisioned" but never connects: shows as missing
             **({"alert_blocking_seconds": 30, "alert_long_running_seconds": 60, "alert_replication": "warning"}
                if args.push else {})},
            {"id": "demo-standby", "name": "Demo standby", "kind": "postgres", "host": "127.0.0.1", "port": standby.port,
             "database": "postgres", "user": "postgres", "password_env": "DEMO_PG_PASSWORD"}]}))
        env = {**os.environ, "MOBILE_DBA_TARGETS": str(tmp / "targets.yaml"), "MOBILE_DBA_USERS": str(tmp / "users.yaml"),
               "MOBILE_DBA_STATE_DIR": str(tmp / "state"), "DEMO_PG_PASSWORD": "unused-trust-auth",
               **({"MOBILE_DBA_POLL_SECONDS": "10",
                   "APNS_TOPIC": os.environ.get("APNS_TOPIC", "az.postgresql.mobiledba")}  # the app's bundle id
                  if args.push else {})}
        gateway = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app",
                                    "--host", "0.0.0.0" if args.lan else "127.0.0.1",
                                    "--port", str(args.gateway_port), "--log-level", "warning"],
                                   cwd=BACKEND, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        url = f"http://{lan_ip() if args.lan else '127.0.0.1'}:{args.gateway_port}"

        def relay_gateway_output() -> None:  # warnings and errors (e.g. APNs rejections) would otherwise be invisible
            for raw in iter(gateway.stderr.readline, b""):
                log(f"[gateway] {raw.decode(errors='replace').rstrip()}")

        threading.Thread(target=relay_gateway_output, daemon=True).start()

        def up() -> bool:
            try:  # always probe loopback: it works whether or not we listen on the LAN
                return urllib.request.urlopen(f"http://127.0.0.1:{args.gateway_port}/healthz", timeout=1).status == 200
            except OSError:
                return False

        wait_until(up, 20, "the gateway to start")
        if args.ready_file:
            fd = os.open(args.ready_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"url": url, "token": token, "enroll_code": enroll_code, "state_dir": str(tmp / "state")}, f)
        log("")
        log("Demo is up. In the app's Settings enter:")
        log(f"  Gateway URL : {url}")
        log(f"  Token       : {token}")
        if enroll_code:
            log(f"  Enrollment  : {enroll_code}   (Settings > Kill approval; one-time, valid 15 min)")
        log("Targets: 'Demo primary' (kill enabled, try it) and 'Demo standby'. Ctrl-C to stop and clean up.")
        if args.lan:
            log("NOTE: listening on all interfaces. The database is a throwaway, but anyone on this network with the token")
            log("      can use this gateway (including cancel/terminate on the demo primary) until you press Ctrl-C.")
        if args.push:
            devices_file = tmp / "state" / "devices.json"

            def registered() -> bool:
                try:
                    return bool(json.loads(devices_file.read_text()))
                except (OSError, ValueError):
                    return False

            log("Push mode: open the app on your phone and ALLOW notifications. Waiting for it to register ...")
            deadline = time.monotonic() + 900
            while not registered() and not stop.is_set() and time.monotonic() < deadline:
                if gateway.poll() is not None:
                    log("gateway exited (see the [gateway] lines above)")
                    return 2
                stop.wait(1)
            if stop.is_set():
                return 0
            if not registered():
                log("No phone registered within 15 minutes; stopping.")
                return 2
            log("Phone registered. Creating the trouble now: expect pushes for blocking (~40 s), long-running (~70 s)")
            log("and replication (~30 s), each once. Watch your lock screen.")
            create_trouble()
            log("Trouble created. Pull to refresh in the app to see it; Ctrl-C to stop and clean up.")
        while not stop.is_set():
            if gateway.poll() is not None:
                log("gateway exited (see the [gateway] lines above)")
                return 2
            stop.wait(1)
        return 0
    except (RuntimeError, OSError, psycopg.Error, common.Failure) as exc:
        log(f"Demo setup failed: {exc}")
        return 2
    finally:
        log("Cleaning up ...")
        if gateway is not None and gateway.poll() is None:
            gateway.terminate()
            try:
                gateway.wait(timeout=10)
            except subprocess.TimeoutExpired:
                gateway.kill()
        if activity is not None:
            activity.stop()
        standby.stop("immediate")
        primary.stop("immediate")
        if tmp.name.startswith("mobile-dba-demo-"):  # only ever delete the directory we created
            shutil.rmtree(tmp, ignore_errors=True)
        log("Done.")


if __name__ == "__main__":
    raise SystemExit(main())
