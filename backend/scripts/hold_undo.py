#!/usr/bin/env python3
"""Hold open Oracle transactions that use undo, until told to stop (SIGTERM / SIGINT), so the app's Undo usage screen can be checked against them.

    ORACLE_DSN=host:1521/service ORACLE_USER=... ORACLE_PASSWORD=... python scripts/hold_undo.py [--dry-run]

Opens two sessions: a big one (60,000 rows inserted and updated) and a small one (2,000 rows), each in its own session-private temporary table
(GLOBAL TEMPORARY ... ON COMMIT PRESERVE ROWS, named MDBA_UNDO_<random>), and leaves the transactions open. Prints one line:

    READY big=<sid> small=<sid>

On stop it rolls back and drops its own temporary tables, nothing else. The sessions are tagged MODULE = mobile-dba-undo-<id>.
The user needs CREATE SESSION and CREATE TABLE, and SELECT on v$session (SELECT_CATALOG_ROLE) to learn its own SID.
"""
from __future__ import annotations

import argparse
import os
import secrets
import signal
import sys
import threading

import oracledb


def connect(module: str) -> oracledb.Connection:
    oracledb.defaults.program = "hold_undo"  # the name v$session.program shows (otherwise the script's full path)
    conn = oracledb.connect(user=os.environ["ORACLE_USER"], password=os.environ["ORACLE_PASSWORD"], dsn=os.environ["ORACLE_DSN"])
    conn.module = module
    return conn


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="connect and show the plan; open no transaction")
    args = ap.parse_args()
    for v in ("ORACLE_DSN", "ORACLE_USER", "ORACLE_PASSWORD"):
        if v not in os.environ:
            print(f"error: {v} is not set", file=sys.stderr)
            return 2
    tag = secrets.token_hex(3)
    plan = [("big", 60_000), ("small", 2_000)]
    if args.dry_run:
        with connect(f"mobile-dba-undo-{tag}") as c:
            print("connected as", c.username, "- would open:", ", ".join(f"{n}={r} rows" for n, r in plan))
        return 0
    held: list[tuple[oracledb.Connection, str]] = []
    sids: dict[str, int] = {}
    for name, rows in plan:
        conn = connect(f"mobile-dba-undo-{tag}-{name}")
        table = f"MDBA_UNDO_{tag.upper()}_{name.upper()}"
        cur = conn.cursor()
        cur.execute(f"CREATE GLOBAL TEMPORARY TABLE {table} (n NUMBER, pad VARCHAR2(200)) ON COMMIT PRESERVE ROWS")
        cur.execute(f"INSERT INTO {table} SELECT level, RPAD('x', 200, 'x') FROM dual CONNECT BY level <= :n", n=rows)
        cur.execute(f"UPDATE {table} SET pad = RPAD('y', 200, 'y')")
        cur.execute("SELECT SYS_CONTEXT('USERENV', 'SID') FROM dual")
        sids[name] = int(cur.fetchone()[0])
        held.append((conn, table))
    print(f"READY big={sids['big']} small={sids['small']}", flush=True)
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    stop.wait()
    for conn, table in held:  # rollback, then drop only what this script created
        try:
            conn.rollback()
            cur = conn.cursor()
            cur.execute(f"TRUNCATE TABLE {table}")
            cur.execute(f"DROP TABLE {table}")
        except Exception as e:  # noqa: BLE001
            print(f"cleanup of {table}: {e}", file=sys.stderr)
        finally:
            conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
