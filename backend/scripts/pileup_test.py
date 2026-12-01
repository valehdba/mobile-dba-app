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

Exit codes: 0 pass, 1 check failed, 2 setup/usage problem. Oracle twin: pileup_oracle_test.py.
"""
from __future__ import annotations

import argparse
import random
import secrets
import threading

import pileup_common as common
from pileup_common import Failure, log, wait_until

import psycopg  # noqa: E402
from psycopg.rows import dict_row  # noqa: E402

from app.db.base import build_lock_tree  # noqa: E402
from app.db.postgres import SESSIONS_SQL  # noqa: E402
from app.models import DBSession  # noqa: E402

TEST_SESSION_OPTIONS = "-c lock_timeout=120s -c idle_session_timeout=300s"  # self-cleaning (PG14+)


def connect(application_name: str, **kw: object) -> psycopg.Connection:
    return psycopg.connect(autocommit=True, application_name=application_name, connect_timeout=5, **kw)


def is_blocked(monitor: psycopg.Connection, pid: int) -> bool:
    row = monitor.execute("SELECT cardinality(pg_blocking_pids(%s)) AS n", (pid,)).fetchone()
    return bool(row and row["n"] > 0)


def tree_direct(monitor: psycopg.Connection) -> list[dict]:
    """The gateway's own SQL and tree builder, run on this connection."""
    rows = monitor.execute(SESSIONS_SQL).fetchall()
    return [n.model_dump(mode="json") for n in build_lock_tree([DBSession(**r) for r in rows])]


class Pileup:
    def __init__(self, monitor: psycopg.Connection, app: str) -> None:
        self.monitor, self.app = monitor, app
        self.classid = random.randint(1, 2**31 - 1)  # private advisory-lock namespace
        self.conns: dict[str, psycopg.Connection] = {}
        self.pids: dict[str, int] = {}
        self.ids: dict[str, str] = {}  # name -> pid as a string (the gateway's session id)
        self.threads: list[threading.Thread] = []

    def _open(self, name: str) -> psycopg.Connection:
        conn = connect(self.app, options=TEST_SESSION_OPTIONS)
        self.conns[name] = conn
        self.pids[name] = conn.info.backend_pid
        self.ids[name] = str(conn.info.backend_pid)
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

    def release(self) -> None:
        """Rollback: closing S1 frees K1; the others then acquire in turn and close themselves."""
        s1 = self.conns.get("S1")
        if s1 is not None:
            try:
                s1.close()
            except psycopg.Error:
                pass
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


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    args = ap.parse_args(argv)
    try:
        token = common.gateway_token(args)
    except Failure as exc:
        log(str(exc))
        return 2

    app = f"mobile-dba-pileup-{secrets.token_hex(3)}"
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
    stop = common.confirm_or_stop(args, "Run against this server?")
    if stop is not None:
        return stop

    try:
        return common.run_scenario(Pileup(monitor, app), lambda: tree_direct(monitor), args, token)
    finally:
        monitor.close()


if __name__ == "__main__":
    raise SystemExit(main())
