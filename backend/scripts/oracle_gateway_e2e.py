#!/usr/bin/env python3
"""End-to-end check of the gateway on a real Oracle database, including kill. Use a test database.

Starts its own gateway (temp config, localhost only, random token) with one Oracle target, then verifies over HTTP:
  * the endpoints an Oracle target supports (sessions, long-running, blocking, lock-tree, top-sql) answer 200,
    and the ones it does not (wait-events, replication, top-sql order_by=temp) say so cleanly
  * KILL on a real session: a victim connection is created by this script, tagged MODULE 'kill-victim-<id>'; the default
    request is a dry run (nothing happens), the confirmed request runs ALTER SYSTEM KILL SESSION and the victim really dies,
    killing it again is a 404, and the audit log shows dry_run, attempt, executed, not_found

It only ever kills the session it created itself. --dry-run shows the plan; --yes confirms.

Environment (never arguments):
    ORACLE_DSN                          host:1521/service
    ORACLE_USER / ORACLE_PASSWORD       the gateway user: SELECT on v_$session, v_$sql, v_$sqlstats, v_$sqlarea,
                                        v_$parameter and ALTER SYSTEM (needed for kill)
    ORACLE_APP_USER / ORACLE_APP_PASSWORD   any user that can CREATE SESSION (the victim)

Exit codes: 0 pass, 1 a check failed, 2 setup problem. See also pileup_oracle_test.py and oracle_top_sql_test.py.
"""
from __future__ import annotations

import argparse
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import pileup_common as common
from pileup_common import log

import httpx  # noqa: E402
import oracledb  # noqa: E402
import yaml  # noqa: E402

from app.users import hash_token  # noqa: E402

BACKEND = Path(__file__).resolve().parents[1]
PORT_ENV = "E2E_GATEWAY_PASSWORD"
results: list[tuple[str, bool]] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    log(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not ok else ""))
    results.append((name, bool(ok)))


def free_port() -> int:
    import socket

    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def scenario(base: str, token: str, tmp: Path) -> None:
    def api(path: str, **kw) -> httpx.Response:
        return httpx.request(kw.pop("method", "GET"), base + path, headers={"Authorization": f"Bearer {token}"},
                             timeout=30, **kw)

    log("1. ENDPOINTS on an Oracle target")
    t = api("/api/targets").json()
    check("target listed as oracle, kill enabled for the operator", t[0]["kind"] == "oracle" and t[0]["allow_kill"], str(t))
    for path in ("sessions", "long-running?min_seconds=0", "blocking", "lock-tree"):
        r = api(f"/api/targets/ora/{path}")
        check(f"GET /{path} -> 200", r.status_code == 200, f"{r.status_code} {r.text[:200]}")
    r = api("/api/targets/ora/top-sql?limit=5")
    j = r.json() if r.status_code == 200 else {}
    check("GET /top-sql -> available, source v$sqlstats, has statements",
          r.status_code == 200 and j.get("available") and j.get("source") == "v$sqlstats" and bool(j.get("statements")),
          f"{r.status_code} {r.text[:200]}")
    check("top-sql order_by=cpu accepted", api("/api/targets/ora/top-sql?order_by=cpu").status_code == 200)
    r = api("/api/targets/ora/top-sql?order_by=temp")
    check("top-sql order_by=temp -> 422 'not available for Oracle'", r.status_code == 422 and "Oracle" in r.text, r.text[:150])
    check("wait-events -> 501 for Oracle", api("/api/targets/ora/wait-events").status_code == 501)
    check("replication -> 501 for Oracle", api("/api/targets/ora/replication").status_code == 501)

    log("2. KILL on a real session")
    module = f"kill-victim-{secrets.token_hex(3)}"
    victim = oracledb.connect(user=os.environ["ORACLE_APP_USER"], password=os.environ["ORACLE_APP_PASSWORD"],
                              dsn=os.environ["ORACLE_DSN"], tcp_connect_timeout=5)
    victim.module = module
    vc = victim.cursor()
    vc.execute("SELECT 1 FROM dual")
    vc.fetchall()
    admin = oracledb.connect(user=os.environ["ORACLE_USER"], password=os.environ["ORACLE_PASSWORD"],
                             dsn=os.environ["ORACLE_DSN"], tcp_connect_timeout=5)
    try:
        ac = admin.cursor()
        ac.execute("SELECT sid, serial# FROM v$session WHERE module = :m", m=module)
        sid, serial = ac.fetchone()
        vid = f"{sid},{serial}"
        check("the victim is visible through the gateway with a sid,serial# id",
              any(s["id"] == vid for s in api("/api/targets/ora/sessions").json()), vid)

        kill = f"/api/targets/ora/sessions/{vid}/kill"
        r = api(kill, method="POST", json={"mode": "terminate"})
        check("default request is a dry run: nothing executed, session described",
              r.status_code == 200 and r.json()["dry_run"] and not r.json()["executed"] and r.json()["session"]["id"] == vid,
              r.text[:200])
        vc.execute("SELECT 1 FROM dual")  # raises if the dry run had killed it
        vc.fetchall()
        check("the victim still works after the dry run", True)

        r = api(kill, method="POST", json={"mode": "terminate", "confirm": True, "dry_run": False})
        check("confirmed request executes ALTER SYSTEM KILL SESSION",
              r.status_code == 200 and r.json()["executed"] and "ALTER SYSTEM KILL SESSION" in r.json()["message"],
              f"{r.status_code} {r.text[:300]}")
        time.sleep(1)
        try:
            vc.execute("SELECT 1 FROM dual")
            vc.fetchall()
            dead, why = False, "still working"
        except oracledb.Error as exc:
            dead, why = True, str(exc).splitlines()[0]
        check("the victim session really is dead", dead, why)
        r = api(kill, method="POST", json={"mode": "terminate", "confirm": True, "dry_run": False})
        check("killing it again -> 404 session not found", r.status_code == 404, f"{r.status_code} {r.text[:120]}")
    finally:
        admin.close()
        try:
            victim.close()
        except oracledb.Error:
            pass
    audit = [json.loads(line) for line in (tmp / "state" / "audit.jsonl").read_text().splitlines()]
    outcomes = [a["outcome"] for a in audit if a["action"] == "kill"]
    check("audit log: dry_run, attempt, executed, not_found", outcomes == ["dry_run", "attempt", "executed", "not_found"],
          str(outcomes))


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
    try:
        probe = oracledb.connect(user=os.environ["ORACLE_USER"], password=os.environ["ORACLE_PASSWORD"],
                                 dsn=os.environ["ORACLE_DSN"], tcp_connect_timeout=5)
        version = probe.version
        probe.close()
    except oracledb.Error as exc:
        log(f"Cannot connect as the gateway user: {exc}")
        return 2
    log(f"Server: Oracle {version}, gateway user {os.environ['ORACLE_USER']}")
    log("Plan: start a local gateway (temp config, 127.0.0.1, random token), call its endpoints, and KILL one session that")
    log("      this script creates itself (MODULE 'kill-victim-...'). No other session or object is touched.")
    stop = common.confirm_or_stop(args, "Run against this database?")
    if stop is not None:
        return stop

    tmp = Path(tempfile.mkdtemp(prefix="mobile-dba-oracle-e2e-"))
    token = secrets.token_urlsafe(24)
    port = free_port()
    (tmp / "targets.yaml").write_text(yaml.safe_dump({"targets": [{
        "id": "ora", "name": "Oracle test", "kind": "oracle", "dsn": os.environ["ORACLE_DSN"],
        "user": os.environ["ORACLE_USER"], "password_env": PORT_ENV, "allow_kill": True}]}))
    (tmp / "users.yaml").write_text(yaml.safe_dump({"users": [
        {"name": "op", "role": "operator", "targets": ["*"], "token_sha256": hash_token(token)}]}))
    env = {**os.environ, "MOBILE_DBA_TARGETS": str(tmp / "targets.yaml"), "MOBILE_DBA_USERS": str(tmp / "users.yaml"),
           "MOBILE_DBA_STATE_DIR": str(tmp / "state"), PORT_ENV: os.environ["ORACLE_PASSWORD"]}
    gateway = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", str(port),
                                "--log-level", "warning"], cwd=BACKEND, env=env, stdout=subprocess.DEVNULL,
                               stderr=subprocess.PIPE)
    base = f"http://127.0.0.1:{port}"
    try:
        try:
            common.wait_until(lambda: _up(base), 20, "the gateway to start")
        except common.Failure as exc:
            log(f"Setup problem: {exc}")
            return 2
        scenario(base, token, tmp)
    except oracledb.Error as exc:
        log(f"  FAIL  Oracle error: {exc}")
        results.append(("scenario completed", False))
    finally:
        gateway.terminate()
        try:
            gateway.wait(timeout=10)
        except subprocess.TimeoutExpired:
            gateway.kill()
        if tmp.name.startswith("mobile-dba-oracle-e2e-"):  # only ever delete the directory we created
            shutil.rmtree(tmp, ignore_errors=True)

    failed = [n for n, ok in results if not ok]
    if failed:
        log(f"FAILED: {len(failed)} of {len(results)} checks")
        return 1
    log(f"ALL {len(results)} CHECKS PASSED")
    return 0


def _up(base: str) -> bool:
    try:
        return httpx.get(f"{base}/healthz", timeout=1).status_code == 200
    except httpx.HTTPError:
        return False


if __name__ == "__main__":
    raise SystemExit(main())
