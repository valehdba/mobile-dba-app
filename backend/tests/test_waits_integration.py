"""Opt-in integration test: real PostgreSQL 14+ and libpq env vars (PGHOST, PGUSER, ...).

    MOBILE_DBA_PILEUP=1 PGHOST=... PGUSER=... .venv/bin/python -m pytest tests/test_waits_integration.py -s

Creates three active sessions (CPU-bound, pg_sleep, advisory-lock wait), samples with the gateway's real
SQL and checks the summary. No tables or data are touched; all sessions are tagged and cancelled at the end.
Skipped by default so a plain `pytest` never touches a database.
"""
import os
import random
import secrets
import threading

import pytest

pytestmark = pytest.mark.skipif(
    os.environ.get("MOBILE_DBA_PILEUP") != "1", reason="set MOBILE_DBA_PILEUP=1 to run against a real PostgreSQL"
)


def test_wait_summary_sees_cpu_sleep_and_lock_on_real_postgres():
    import time

    import psycopg
    from psycopg.rows import dict_row

    from app.db.postgres import WAITS_SQL, sample_waits
    from app.db.waits import summarize

    app = f"mobile-dba-waits-{secrets.token_hex(3)}"
    classid = random.randint(1, 2**31 - 1)
    opts = "-c lock_timeout=120s -c idle_session_timeout=300s"

    def conn(name: str, **kw):
        return psycopg.connect(autocommit=True, application_name=name, connect_timeout=5, **kw)

    monitor = conn(f"{app}-monitor", row_factory=dict_row)
    holder = conn(app, options=opts)
    holder.execute("SELECT pg_advisory_lock(%s, 1)", (classid,))

    def run(sql: str, *params) -> None:
        c = conn(app, options=opts)
        try:
            c.execute(sql, params)
        except psycopg.Error:
            pass  # cancelled at teardown
        finally:
            c.close()

    threads = [
        threading.Thread(target=run, args=("SELECT pg_sleep(60)",), daemon=True),
        threading.Thread(target=run, args=("SELECT count(*) FROM generate_series(1, 5000000000)",), daemon=True),
        threading.Thread(target=run, args=("SELECT pg_advisory_lock(%s, 1)", classid), daemon=True),
    ]
    try:
        for t in threads:
            t.start()
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:  # wait until all three show up in the expected state
            seen = {r["wait_type"] for r in monitor.execute(WAITS_SQL).fetchall()}
            if {"Timeout", "Lock", "CPU"} <= seen:
                break
            time.sleep(0.2)
        else:
            pytest.fail(f"test sessions never reached the expected waits; saw {seen}")

        s = summarize(sample_waits(monitor, 5, 100), 100)
    finally:
        monitor.execute("SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = %s", (app,))
        holder.close()
        for t in threads:
            t.join(timeout=20)
        monitor.close()

    groups = {g.wait_type: g for g in s.groups}
    assert groups["Timeout"].events[0].wait_event == "PgSleep"
    assert groups["Lock"].events[0].wait_event == "advisory"
    assert "CPU" in groups
    assert s.samples == 5 and s.avg_active_sessions == pytest.approx(3.0, abs=0.01)  # three busy sessions throughout
    assert round(sum(g.percent for g in s.groups), 1) == 100.0
