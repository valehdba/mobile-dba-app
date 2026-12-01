#!/usr/bin/env python3
"""Create a real lock pile-up on Oracle and verify the lock tree matches it.

Shape built with DBMS_LOCK user locks (numeric ids), so no tables are created, no data is touched and
nothing is written to SYS.DBMS_LOCK_ALLOCATED (that only happens with ALLOCATE_UNIQUE, which is not used):

    S1 holds K1                    <- root blocker
    |- S2 holds K2, waits for K1
    |   `- S3 waits for K2
    `- S4 waits for K1

Checks, in order:
  1. DIRECT: the gateway's real v$session SQL + row mapping + build_lock_tree() give exactly that tree.
  2. GATEWAY (optional): GET /api/targets/{id}/lock-tree returns the same tree over HTTP.
  3. RESOLVED: after the pile-up is released, none of the test sessions remain in the tree.

Connection settings come from environment variables, never arguments (no credentials in `ps` or history):
    ORACLE_USER, ORACLE_PASSWORD, ORACLE_DSN   e.g. host:1521/service_name     (gateway: MOBILE_DBA_TOKEN)

Privileges needed by the test user: CREATE SESSION, SELECT on V_$SESSION and V_$SQL (or SELECT_CATALOG_ROLE),
EXECUTE on SYS.DBMS_LOCK. Optional ALTER SYSTEM, used only to clear stragglers tagged with this run's MODULE.

Safety: test sessions set V$SESSION.MODULE='mobile-dba-pileup-<run id>', use a random lock-id range, and every
waiter has a 120 s lock timeout, so nothing stays blocked if this script is killed. Closing S1 is the rollback.
Single instance only: v$session is per instance, so on RAC connect to one instance, not the SCAN listener.

Exit codes: 0 pass, 1 check failed, 2 setup/usage problem. PostgreSQL twin: pileup_test.py.
"""
from __future__ import annotations

import argparse
import os
import random
import secrets
import threading

import pileup_common as common
from pileup_common import Failure, log, wait_until

import oracledb  # noqa: E402

from app.db.base import build_lock_tree  # noqa: E402
from app.db.oracle import SESSIONS_SQL, sessions_from_rows  # noqa: E402

LOCK_WAIT_SECONDS = 120
ENV_VARS = ("ORACLE_USER", "ORACLE_PASSWORD", "ORACLE_DSN")
REQUEST_RESULTS = {1: "timeout", 2: "deadlock", 3: "parameter error", 4: "already owned", 5: "illegal lock handle"}

# Named notation selects the INTEGER-id overload of DBMS_LOCK.REQUEST.
REQUEST_SQL = """
DECLARE
  r INTEGER;
BEGIN
  r := DBMS_LOCK.REQUEST(id => :lock_id, lockmode => DBMS_LOCK.X_MODE,
                         timeout => :wait_secs, release_on_commit => FALSE);
  :result := r;
END;"""


def connect(module: str) -> oracledb.Connection:
    conn = oracledb.connect(
        user=os.environ["ORACLE_USER"],
        password=os.environ["ORACLE_PASSWORD"],
        dsn=os.environ["ORACLE_DSN"],
        tcp_connect_timeout=5,
    )
    conn.module = module  # shows up as V$SESSION.MODULE; used to scope any cleanup to this run
    return conn


def request_lock(conn: oracledb.Connection, lock_id: int, wait_secs: int) -> int:
    """DBMS_LOCK.REQUEST: 0 = granted, otherwise see REQUEST_RESULTS."""
    with conn.cursor() as cur:
        out = cur.var(int)
        cur.execute(REQUEST_SQL, lock_id=lock_id, wait_secs=wait_secs, result=out)
        return int(out.getvalue())


def whoami(conn: oracledb.Connection) -> tuple[int, int, str]:
    """(sid, serial#, instance number) of this connection's own session."""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT s.sid, s.serial#, SYS_CONTEXT('USERENV', 'INSTANCE') "
            "FROM v$session s WHERE s.sid = SYS_CONTEXT('USERENV', 'SID')"
        )
        sid, serial, inst = cur.fetchone()
    return int(sid), int(serial), str(inst)


def is_blocked(monitor: oracledb.Connection, sid: int) -> bool:
    with monitor.cursor() as cur:
        cur.execute("SELECT blocking_session FROM v$session WHERE sid = :sid", sid=sid)
        row = cur.fetchone()
    return bool(row and row[0] is not None)


def scalar(conn: oracledb.Connection, sql: str):
    with conn.cursor() as cur:
        cur.execute(sql)
        return cur.fetchone()[0]


def tree_direct(monitor: oracledb.Connection) -> list[dict]:
    """The gateway's own SQL, row mapping and tree builder, run on this connection."""
    with monitor.cursor() as cur:
        cur.execute(SESSIONS_SQL)
        cols = [d[0].lower() for d in cur.description]
        rows = [dict(zip(cols, r)) for r in cur.fetchall()]
    return [n.model_dump(mode="json") for n in build_lock_tree(sessions_from_rows(rows))]


class Pileup:
    def __init__(self, monitor: oracledb.Connection, module: str, instance: str) -> None:
        self.monitor, self.module, self.instance = monitor, module, instance
        base = random.randint(1, 1_073_741_000)  # user lock ids are 0..1073741823
        self.keys = {1: base, 2: base + 1}
        self.conns: dict[str, oracledb.Connection] = {}
        self.sids: dict[str, int] = {}
        self.ids: dict[str, str] = {}  # name -> "sid,serial#" (the gateway's session id)
        self.threads: list[threading.Thread] = []

    def _open(self, name: str) -> oracledb.Connection:
        conn = connect(self.module)
        self.conns[name] = conn
        sid, serial, inst = whoami(conn)
        self.sids[name], self.ids[name] = sid, f"{sid},{serial}"
        if inst != self.instance:
            raise Failure(
                f"{name} landed on instance {inst}, the monitor is on {self.instance}. "
                "v$session is per instance: connect to one instance, not the SCAN listener."
            )
        return conn

    def _lock_now(self, name: str, key: int) -> None:
        rc = request_lock(self.conns[name], self.keys[key], 0)  # 0 = fail fast if already held
        if rc != 0:
            raise Failure(f"{name} could not take lock K{key}: DBMS_LOCK.REQUEST returned {rc} ({REQUEST_RESULTS.get(rc)})")

    def _lock_in_background(self, name: str, key: int) -> None:
        conn = self.conns[name]

        def work() -> None:
            try:
                request_lock(conn, self.keys[key], LOCK_WAIT_SECONDS)  # blocks until the holder lets go
            except oracledb.Error:
                pass  # session killed or connection lost: expected on teardown paths
            finally:
                try:
                    conn.close()  # ends the session, releasing whatever it held
                except oracledb.Error:
                    pass

        t = threading.Thread(target=work, daemon=True)
        t.start()
        self.threads.append(t)

    def build(self, timeout: float) -> None:
        self._open("S1")
        self._open("S2")
        self._lock_now("S1", 1)  # S1 holds K1
        self._lock_now("S2", 2)  # S2 holds K2 ...
        self._lock_in_background("S2", 1)  # ... then waits for K1
        wait_until(lambda: is_blocked(self.monitor, self.sids["S2"]), timeout, "S2 to block on S1")
        self._open("S3")
        self._lock_in_background("S3", 2)  # S3 waits for K2 (held by S2)
        wait_until(lambda: is_blocked(self.monitor, self.sids["S3"]), timeout, "S3 to block on S2")
        self._open("S4")
        self._lock_in_background("S4", 1)  # S4 waits for K1 (held by S1)
        wait_until(lambda: is_blocked(self.monitor, self.sids["S4"]), timeout, "S4 to block on S1")

    def release(self) -> None:
        """Rollback: closing S1 frees K1; the others then acquire in turn and close themselves."""
        s1 = self.conns.get("S1")
        if s1 is not None:
            try:
                s1.close()
            except oracledb.Error:
                pass
        for t in self.threads:
            t.join(timeout=20)
        with self.monitor.cursor() as cur:
            cur.execute("SELECT sid, serial# FROM v$session WHERE module = :m", m=self.module)
            leftover = cur.fetchall()
        if not leftover:
            return
        log(f"  {len(leftover)} test session(s) still present; trying to clear them (scoped to MODULE '{self.module}')")
        try:
            with self.monitor.cursor() as cur:
                for sid, serial in leftover:  # ints from the data dictionary, safe to inline
                    cur.execute(f"ALTER SYSTEM KILL SESSION '{int(sid)},{int(serial)}' IMMEDIATE")
        except oracledb.Error as exc:
            log(f"  could not kill them ({str(exc).splitlines()[0]}); they time out on their own within {LOCK_WAIT_SECONDS}s")
        for t in self.threads:
            t.join(timeout=5)


def preflight(monitor: oracledb.Connection) -> tuple[list[str], str]:
    """Returns (problems, instance). Read-only: touches data dictionary views only."""
    problems: list[str] = []
    try:
        scalar(monitor, "SELECT COUNT(*) FROM v$session WHERE 1 = 0")
    except oracledb.Error:
        problems.append("cannot SELECT from V$SESSION: GRANT SELECT ON sys.v_$session TO <user> (and v_$sql), or SELECT_CATALOG_ROLE")
    if scalar(monitor, "SELECT COUNT(*) FROM all_procedures WHERE owner = 'SYS' AND object_name = 'DBMS_LOCK' "
                       "AND procedure_name = 'REQUEST'") == 0:
        problems.append("no EXECUTE on DBMS_LOCK: GRANT EXECUTE ON sys.dbms_lock TO <user>")
    instance = str(scalar(monitor, "SELECT SYS_CONTEXT('USERENV', 'INSTANCE') FROM dual"))
    return problems, instance


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    args = ap.parse_args(argv)
    try:
        token = common.gateway_token(args)
    except Failure as exc:
        log(str(exc))
        return 2

    missing = [v for v in ENV_VARS if not os.environ.get(v)]
    if missing:
        log(f"Set {', '.join(missing)} (credentials come from the environment, never from arguments).")
        return 2

    module = f"mobile-dba-pileup-{secrets.token_hex(3)}"
    try:
        monitor = connect(f"{module}-monitor")
        monitor.call_timeout = 10_000
        problems, instance = preflight(monitor)
        db = scalar(monitor, "SELECT SYS_CONTEXT('USERENV', 'DB_NAME') FROM dual")
        who = scalar(monitor, "SELECT SYS_CONTEXT('USERENV', 'SESSION_USER') FROM dual")
        clustered = str(scalar(monitor, "SELECT value FROM v$parameter WHERE name = 'cluster_database'")).upper() == "TRUE"
    except oracledb.Error as exc:
        log(f"Cannot connect or inspect (check ORACLE_USER / ORACLE_PASSWORD / ORACLE_DSN, V$ access): {exc}")
        return 2

    log(f"Server: Oracle {monitor.version}, database {db}, instance {instance}, user {who}")
    if clustered:
        log("  note: RAC database. Sessions must all land on this one instance; use an instance-specific service.")
    if problems:
        for p in problems:
            log(f"  MISSING PRIVILEGE: {p}")
        monitor.close()
        return 2
    log(f"Plan: 4 sessions with MODULE '{module}' build a 3-level lock pile-up using DBMS_LOCK user locks.")
    log("      No tables are created and no data is read or changed. Everything is released at the end.")
    stop = common.confirm_or_stop(args, "Run against this database?")
    if stop is not None:
        monitor.close()
        return stop

    try:
        return common.run_scenario(Pileup(monitor, module, instance), lambda: tree_direct(monitor), args, token)
    finally:
        monitor.close()


if __name__ == "__main__":
    raise SystemExit(main())
