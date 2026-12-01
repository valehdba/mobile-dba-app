#!/usr/bin/env python3
"""Create a real lock pile-up on PostgreSQL and verify the lock tree matches it.

Shape built (using session-level advisory locks, so no tables or data are touched):

    S1 holds K1                    <- root blocker
    |- S2 holds K2, waits for K1
    |   `- S3 waits for K2
    `- S4 waits for K1

Checks, in order:
  1. DIRECT: the gateway's real pg_stat_activity SQL + build_lock_tree() return exactly that tree.
  2. GATEWAY (optional): GET /api/targets/{id}/lock-tree returns the same tree over HTTP.
  3. RESOLVED: after the pile-up is released, none of the test sessions remain in the tree.

Connection settings come from the standard libpq environment (PGHOST, PGPORT, PGUSER, PGDATABASE,
PGSERVICE, ~/.pgpass ...), never from arguments, so no credentials appear in `ps` or shell history.
The gateway token comes from MOBILE_DBA_TOKEN. Needs PostgreSQL 14+.

Safety: test sessions are tagged application_name='mobile-dba-pileup-<run id>', use a random advisory
lock namespace, and carry lock_timeout / idle_session_timeout so they clean themselves up even if this
script is killed. The only terminate call is scoped to that exact application_name.

Exit codes: 0 pass, 1 check failed, 2 setup/usage problem.
"""
from __future__ import annotations

import argparse
import os
import random
import secrets
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))  # make `app` importable

import psycopg  # noqa: E402
from psycopg.rows import dict_row  # noqa: E402

from app.db.base import build_lock_tree  # noqa: E402
from app.db.postgres import SESSIONS_SQL  # noqa: E402
from app.models import DBSession  # noqa: E402

TEST_SESSION_OPTIONS = "-c lock_timeout=120s -c idle_session_timeout=300s"  # self-cleaning (PG14+)


class Failure(Exception):
    """A check did not hold."""


def log(msg: str) -> None:
    print(msg, flush=True)


def connect(application_name: str, **kw: object) -> psycopg.Connection:
    return psycopg.connect(autocommit=True, application_name=application_name, connect_timeout=5, **kw)


def wait_until(predicate, timeout: float, what: str) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.2)
    raise Failure(f"timed out after {timeout:.0f}s waiting for: {what}")


def is_blocked(monitor: psycopg.Connection, pid: int) -> bool:
    row = monitor.execute("SELECT cardinality(pg_blocking_pids(%s)) AS n", (pid,)).fetchone()
    return bool(row and row["n"] > 0)


# ---- tree helpers (work on the gateway's JSON shape, from either source) ----------------------


def pid_of(node: dict) -> int:
    return int(node["session"]["id"])


def subshape(node: dict) -> dict:
    return {pid_of(c): subshape(c) for c in node["children"]}


def all_pids(nodes: list[dict]) -> set[int]:
    out: set[int] = set()
    for n in nodes:
        out.add(pid_of(n))
        out |= all_pids(n["children"])
    return out


def render(node: dict, names: dict[int, str], depth: int = 0) -> str:
    pid = pid_of(node)
    label = names.get(pid, "other")
    line = f"{'    ' * depth}{'|- ' if depth else ''}{label} pid={pid} waiting_below={node['descendants']}"
    return "\n".join([line] + [render(c, names, depth + 1) for c in node["children"]])


def tree_direct(monitor: psycopg.Connection) -> list[dict]:
    """The gateway's own SQL and tree builder, run on this connection."""
    rows = monitor.execute(SESSIONS_SQL).fetchall()
    return [n.model_dump(mode="json") for n in build_lock_tree([DBSession(**r) for r in rows])]


def tree_gateway(url: str, target: str, token: str) -> list[dict]:
    import httpx

    r = httpx.get(
        f"{url.rstrip('/')}/api/targets/{target}/lock-tree",
        headers={"Authorization": f"Bearer {token}"},
        timeout=20,
    )
    if r.status_code != 200:
        raise Failure(f"gateway returned HTTP {r.status_code}: {r.text[:200]}")
    return r.json()


# ---- the pile-up ----------------------------------------------------------------------------


class Pileup:
    def __init__(self, monitor: psycopg.Connection, app: str) -> None:
        self.monitor, self.app = monitor, app
        self.classid = random.randint(1, 2**31 - 1)  # private advisory-lock namespace
        self.conns: dict[str, psycopg.Connection] = {}
        self.pids: dict[str, int] = {}
        self.threads: list[threading.Thread] = []

    def _open(self, name: str) -> psycopg.Connection:
        conn = connect(self.app, options=TEST_SESSION_OPTIONS)
        self.conns[name] = conn
        self.pids[name] = conn.info.backend_pid
        return conn

    def _lock_now(self, conn: psycopg.Connection, key: int) -> None:
        conn.execute("SELECT pg_advisory_lock(%s, %s)", (self.classid, key))

    def _lock_in_background(self, conn: psycopg.Connection, key: int) -> None:
        def work() -> None:
            try:
                self._lock_now(conn, key)  # blocks until the holder lets go
            except psycopg.Error:
                pass  # terminated or lock_timeout: expected on teardown paths
            finally:
                try:
                    conn.close()  # releases whatever this session held
                except psycopg.Error:
                    pass

        t = threading.Thread(target=work, daemon=True)
        t.start()
        self.threads.append(t)

    def build(self, timeout: float) -> None:
        s1, s2 = self._open("S1"), self._open("S2")
        self._lock_now(s1, 1)  # S1 holds K1
        self._lock_now(s2, 2)  # S2 holds K2 ...
        self._lock_in_background(s2, 1)  # ... then waits for K1
        wait_until(lambda: is_blocked(self.monitor, self.pids["S2"]), timeout, "S2 to block on S1")
        self._lock_in_background(self._open("S3"), 2)  # S3 waits for K2 (held by S2)
        wait_until(lambda: is_blocked(self.monitor, self.pids["S3"]), timeout, "S3 to block on S2")
        self._lock_in_background(self._open("S4"), 1)  # S4 waits for K1 (held by S1)
        wait_until(lambda: is_blocked(self.monitor, self.pids["S4"]), timeout, "S4 to block on S1")

    @property
    def expected(self) -> dict[int, dict]:
        p = self.pids
        return {p["S1"]: {p["S2"]: {p["S3"]: {}}, p["S4"]: {}}}

    def release(self) -> None:
        """Rollback: closing S1 frees K1; the others then acquire in turn and close themselves."""
        self.conns["S1"].close()
        for t in self.threads:
            t.join(timeout=20)
        leftover = self.monitor.execute(
            "SELECT pid FROM pg_stat_activity WHERE application_name = %s", (self.app,)
        ).fetchall()
        if leftover:  # only ever our own tagged sessions
            log(f"  forcing {len(leftover)} leftover test session(s) closed")
            self.monitor.execute(
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = %s",
                (self.app,),
            )
            for t in self.threads:
                t.join(timeout=5)


def check_tree(label: str, tree: list[dict], pile: Pileup) -> None:
    names = {pid: n for n, pid in pile.pids.items()}
    roots = [n for n in tree if pid_of(n) == pile.pids["S1"]]
    if not roots:
        raise Failure(f"{label}: S1 (pid {pile.pids['S1']}) is not a root of the lock tree")
    root = roots[0]
    log(f"  {label} tree:\n" + "\n".join("    " + ln for ln in render(root, names).splitlines()))

    problems: list[str] = []
    if {pid_of(root): subshape(root)} != pile.expected:
        problems.append(f"shape differs; expected {pile.expected}, got {{{pid_of(root)}: {subshape(root)}}}")
    if root["descendants"] != 3:
        problems.append(f"root.descendants is {root['descendants']}, expected 3")
    kids = [pid_of(c) for c in root["children"]]
    if kids != [pile.pids["S2"], pile.pids["S4"]]:
        problems.append(f"children order {kids}, expected larger subtree (S2) first, then S4")
    by_pid = {pid_of(c): c for c in root["children"]}
    s2 = by_pid.get(pile.pids["S2"])
    if s2 and s2["descendants"] != 1:
        problems.append(f"S2.descendants is {s2['descendants']}, expected 1")
    if s2 and s2["children"]:
        s3 = s2["children"][0]["session"]
        if s3["blocked_by"] != [str(pile.pids["S2"])]:
            problems.append(f"S3.blocked_by is {s3['blocked_by']}, expected ['{pile.pids['S2']}']")
    if root["session"]["blocked_by"]:
        problems.append(f"root blocker S1 reports blocked_by={root['session']['blocked_by']}")
    if problems:
        raise Failure(f"{label}: " + "; ".join(problems))
    log(f"  PASS  {label}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="connect and report the plan; create nothing")
    ap.add_argument("--yes", action="store_true", help="skip the confirmation prompt (needed when not on a TTY)")
    ap.add_argument("--gateway-url", help="also verify GET /lock-tree on this gateway (must watch the same server)")
    ap.add_argument("--target", help="gateway target id for that server (required with --gateway-url)")
    ap.add_argument("--timeout", type=float, default=15, help="seconds to wait for each step (default 15)")
    args = ap.parse_args(argv)

    token = os.environ.get("MOBILE_DBA_TOKEN", "")
    if args.gateway_url and not (args.target and token):
        log("--gateway-url needs --target and the MOBILE_DBA_TOKEN environment variable")
        return 2

    run_id = secrets.token_hex(3)
    app = f"mobile-dba-pileup-{run_id}"
    try:
        monitor = connect(
            f"{app}-monitor",
            row_factory=dict_row,
            options="-c statement_timeout=10s -c default_transaction_read_only=on",
        )
        info = monitor.execute(
            "SELECT current_setting('server_version') AS version, "
            "current_setting('server_version_num')::int AS num, current_database() AS db, "
            "current_user AS usr, coalesce(inet_server_addr()::text, 'local socket') AS host"
        ).fetchone()
    except psycopg.Error as exc:
        log(f"Cannot connect (check PGHOST/PGUSER/PGDATABASE/PGPASSWORD or ~/.pgpass): {exc}")
        return 2

    log(f"Server: PostgreSQL {info['version']} at {info['host']}, database {info['db']}, role {info['usr']}")
    if info["num"] < 140000:
        log("PostgreSQL 14 or newer is required (idle_session_timeout); aborting.")
        return 2
    log(f"Plan: 4 sessions tagged '{app}' build a 3-level lock pile-up with advisory locks.")
    log("      No tables are created and no data is read or changed. Everything is released at the end.")
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0
    if not args.yes:
        if not sys.stdin.isatty():
            log("Not a terminal: pass --yes to confirm.")
            return 2
        if input("Run against this server? [y/N] ").strip().lower() != "y":
            log("Aborted.")
            return 2

    pile = Pileup(monitor, app)
    failures: list[str] = []
    try:
        log("Building pile-up ...")
        try:
            pile.build(args.timeout)
        except Failure as exc:
            log(f"  FAIL  setup: {exc}")
            return 2
        log("  " + ", ".join(f"{n}=pid {p}" for n, p in pile.pids.items()))

        steps = [("direct", lambda: tree_direct(monitor))]
        if args.gateway_url:
            steps.append(("gateway", lambda: tree_gateway(args.gateway_url, args.target, token)))
        for label, fetch in steps:
            try:
                check_tree(label, fetch(), pile)
            except Failure as exc:
                log(f"  FAIL  {exc}")
                failures.append(label)
    finally:
        log("Releasing pile-up ...")
        pile.release()

    gone = set(pile.pids.values())  # always verify resolution, even after a failed check
    for label, fetch in steps:
        try:
            left = gone & all_pids(fetch())
        except Failure as exc:
            log(f"  FAIL  resolved/{label}: {exc}")
            failures.append(f"resolved/{label}")
            continue
        if left:
            log(f"  FAIL  resolved/{label}: test sessions still in the tree: {sorted(left)}")
            failures.append(f"resolved/{label}")
        else:
            log(f"  PASS  resolved/{label} (tree no longer contains the test sessions)")

    monitor.close()
    if failures:
        log(f"FAILED: {', '.join(failures)}")
        return 1
    log("ALL CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
