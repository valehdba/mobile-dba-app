#!/usr/bin/env python3
"""Hold a real lock pile-up open until told to stop (SIGTERM / SIGINT), so something else can look at it.

Same shape as pileup_test.py / pileup_oracle_test.py (S1 holds K1; S2 holds K2 and waits for K1; S3 waits for K2; S4 waits for K1),
but instead of checking and releasing, it prints a READY line and waits. Used by scripts/direct_e2e.sh so the app's lock tree can
be verified against a real pile-up through the UI.

    PGHOST=... PGUSER=... PGDATABASE=... PGPASSWORD=... python scripts/hold_pileup.py pg
    ORACLE_DSN=... ORACLE_USER=... ORACLE_PASSWORD=... python scripts/hold_pileup.py oracle

Uses only advisory locks / DBMS_LOCK user locks: no tables, no data. Releasing is just closing the connections.
"""
from __future__ import annotations

import argparse
import secrets
import signal
import sys
import threading

import pileup_common as common
from pileup_common import log


def hold_pg() -> object:
    import psycopg
    from psycopg.rows import dict_row

    import pileup_test as pg

    app = f"mobile-dba-hold-{secrets.token_hex(3)}"
    monitor = psycopg.connect(autocommit=True, application_name=f"{app}-monitor", row_factory=dict_row)
    pile = pg.Pileup(monitor, app)
    pile.build(15)
    return pile


def hold_oracle() -> object:
    import oracledb

    import pileup_oracle_test as ora

    module = f"mobile-dba-hold-{secrets.token_hex(3)}"
    monitor = ora.connect(f"{module}-monitor")
    instance = str(ora.scalar(monitor, "SELECT SYS_CONTEXT('USERENV', 'INSTANCE') FROM dual"))
    pile = ora.Pileup(monitor, module, instance)
    pile.build(15)
    return pile


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("engine", choices=["pg", "oracle"])
    args = ap.parse_args()
    stop = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    try:
        pile = hold_pg() if args.engine == "pg" else hold_oracle()
    except Exception as exc:  # noqa: BLE001  (setup problem: say so and exit non-zero)
        log(f"could not build the pile-up: {exc}")
        return 2
    log("READY " + " ".join(f"{n}={i}" for n, i in pile.ids.items()))
    stop.wait()
    pile.release()
    log("released")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
