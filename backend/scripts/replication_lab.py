#!/usr/bin/env python3
"""Build a throwaway PostgreSQL primary + streaming standby on localhost and verify the replication view.

Uses locally installed PostgreSQL 14+ binaries (initdb, pg_ctl, pg_basebackup). Everything lives in a fresh temp
directory, listens on 127.0.0.1 only (random free ports, trust auth, no unix socket) and is deleted at the end.
Nothing touches any existing server.

Scenarios, each checked against the gateway's real SQL (app.db.postgres.fetch_replication) on both servers:
  1. HEALTHY   streaming pair, replication slot active                       -> severity ok
  2. LAGGING   standby replay paused while >=150 MB of WAL is written        -> warning, bytes behind, "replay is paused"
  3. CAUGHT UP replay resumed                                                -> back to ok
  4. SLOT      standby stopped: the slot goes inactive and keeps WAL         -> warning "slot is inactive", retained grows
  5. ALERTS    throughout, the gateway's real alert poller watches the primary (only APNs is faked):
               healthy -> no push; lag -> exactly one push; recovery -> silence; inactive slot -> one more push.
  6. MISSING   the standby is an *expected* one: stopping it shows as missing at once and alerts once after the 2-poll
               grace period; restarting it is silent; stopping it again alerts again.

Usage:  python scripts/replication_lab.py [--pg-bin DIR] [--dry-run]
Exit codes: 0 pass, 1 a check failed, 2 setup problem (no binaries, initdb failed, ...).
"""
from __future__ import annotations

import argparse
import asyncio
import glob
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import pileup_common as common
from pileup_common import Failure, log, wait_until

import psycopg  # noqa: E402
import yaml  # noqa: E402
from psycopg.rows import dict_row  # noqa: E402

from app.alerts import run_poller  # noqa: E402
from app.config import Target  # noqa: E402
from app.db.postgres import PostgresAdapter, fetch_replication  # noqa: E402
from app.db.replication import apply_expected  # noqa: E402
from app.devices import DeviceStore  # noqa: E402
from app.users import UserDirectory, hash_token  # noqa: E402

MiB = 2**20
SLOT = "lab_slot"
STANDBY_NAME = "lab-replica"  # cluster_name: becomes the standby's application_name on the primary
STANDBY_OPTS = f"-c cluster_name={STANDBY_NAME}"
results: list[tuple[str, bool]] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    log(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not ok else ""))
    results.append((name, ok))


def find_pg_bin(explicit: str | None) -> Path | None:
    candidates = [explicit, os.environ.get("PG_BIN")]
    which = shutil.which("initdb")
    if which:
        candidates.append(str(Path(which).parent))
    candidates += sorted(glob.glob("/opt/homebrew/opt/postgresql@*/bin"), reverse=True)
    candidates += sorted(glob.glob("/usr/lib/postgresql/*/bin"), reverse=True)
    for c in candidates:
        if c and (Path(c) / "initdb").exists() and (Path(c) / "pg_basebackup").exists():
            return Path(c)
    return None


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Cluster:
    def __init__(self, pg_bin: Path, datadir: Path, port: int, log_file: Path) -> None:
        self.bin, self.dir, self.port, self.log_file = pg_bin, datadir, port, log_file

    def start(self, extra: str = "") -> None:
        opts = (f"-p {self.port} -c listen_addresses=127.0.0.1 -c unix_socket_directories= -c max_connections=60 "
                f"-c wal_level=replica -c max_wal_senders=5 -c max_replication_slots=5 -c hot_standby=on {extra}").strip()
        run([self.bin / "pg_ctl", "-D", self.dir, "-w", "-l", self.log_file, "-o", opts, "start"])

    def stop(self, mode: str = "fast") -> None:
        subprocess.run([self.bin / "pg_ctl", "-D", self.dir, "-m", mode, "-w", "stop"], capture_output=True)

    def connect(self) -> psycopg.Connection:
        return psycopg.connect(host="127.0.0.1", port=self.port, user="postgres", dbname="postgres",
                               autocommit=True, row_factory=dict_row, connect_timeout=5)


def run(cmd: list) -> str:
    try:
        return subprocess.run([str(c) for c in cmd], check=True, capture_output=True, text=True).stdout
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"{Path(str(cmd[0])).name} failed: {exc.stderr.strip() or exc.stdout.strip()}") from exc


PROBE: "AlertProbe | None" = None


class AlertProbe:
    """The gateway's real alert poller watching the primary, in a background thread. Only APNs is faked."""

    def __init__(self, primary: Cluster, tmp: Path) -> None:
        os.environ["LAB_PG_PASSWORD"] = "unused-trust-auth"  # trust auth ignores it; Target requires one
        (tmp / "users.yaml").write_text(yaml.safe_dump({"users": [
            {"name": "lab", "role": "viewer", "targets": ["*"], "token_sha256": hash_token("lab-token")}]}))
        devices = DeviceStore(tmp / "devices.json")
        devices.add("ab" * 32, True, "lab")
        self.sent: list[tuple[str, str]] = []
        probe = self

        class FakeApns:
            async def send(self, token, sandbox, title, body, thread_id):  # noqa: ANN001
                probe.sent.append((title, body))
                return True

        target = Target(id="lab", name="Lab primary", kind="postgres", user="postgres", password_env="LAB_PG_PASSWORD",
                        host="127.0.0.1", port=primary.port, database="postgres", alert_replication="warning",
                        expected_standbys=[STANDBY_NAME], standby_missing_polls=2)
        self._args = ([target], lambda t: PostgresAdapter(t), FakeApns(), devices, UserDirectory(tmp / "users.yaml"), 0.3)
        self._loop = asyncio.new_event_loop()
        self._task: asyncio.Task | None = None
        self._thread = threading.Thread(target=self._run, daemon=True)

    def _run(self) -> None:
        asyncio.set_event_loop(self._loop)
        self._task = self._loop.create_task(run_poller(*self._args))
        try:
            self._loop.run_until_complete(self._task)
        except asyncio.CancelledError:
            pass

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        if self._thread.is_alive() and self._task is not None:
            self._loop.call_soon_threadsafe(self._task.cancel)
            self._thread.join(timeout=10)


def scenario(primary: Cluster, standby: Cluster, tmp: Path) -> None:
    global PROBE
    p, s = primary.connect(), standby.connect()
    slot = lambda st: next((x for x in st.slots if x.slot_name == SLOT), None)  # noqa: E731

    wait_until(lambda: any(r.state == "streaming" for r in fetch_replication(p).replicas), 30, "standby to start streaming")

    log("1. HEALTHY streaming pair")
    pv, sv = fetch_replication(p), fetch_replication(s)
    check("primary: role primary, 1 standby, streaming, async",
          pv.role == "primary" and len(pv.replicas) == 1 and pv.replicas[0].state == "streaming"
          and pv.replicas[0].sync_state == "async", str(pv.replicas))
    check("primary: slot present and active", slot(pv) is not None and slot(pv).active, str(pv.slots))
    check("primary: severity ok", pv.severity == "ok", f"{pv.severity} {[x.issues for x in pv.replicas]}")
    check("standby: role standby, receiver streaming, not paused",
          sv.role == "standby" and sv.standby.receiver_status == "streaming" and not sv.standby.replay_paused, str(sv.standby))
    check("standby: sender host reported", sv.standby.sender_host == "127.0.0.1", str(sv.standby.sender_host))
    check("standby: severity ok", sv.severity == "ok", f"{sv.severity} {sv.standby.issues}")
    PROBE = probe = AlertProbe(primary, tmp)
    probe.start()
    time.sleep(1.5)  # several polls
    check("alerts: a healthy pair sends no push", probe.sent == [], str(probe.sent))

    log("2. LAGGING: pause replay, write ~270 MB of WAL on the primary")
    s.execute("SELECT pg_wal_replay_pause()")
    p.execute("CREATE TABLE lab_wal AS SELECT g AS id, repeat('x', 200) AS pad FROM generate_series(1, 1000000) g")
    wait_until(lambda: (fetch_replication(p).replicas or [None])[0] is not None
               and (fetch_replication(p).replicas[0].replay_lag_bytes or 0) >= 100 * MiB, 60, "replay lag to reach 100 MiB")
    pv, sv = fetch_replication(p), fetch_replication(s)
    r = pv.replicas[0]
    check("primary: replay lag >= 100 MiB", r.replay_lag_bytes >= 100 * MiB, str(r.replay_lag_bytes))
    check("primary: WAL was received but not replayed (write lag << replay lag)",
          r.write_lag_bytes < r.replay_lag_bytes, f"write={r.write_lag_bytes} replay={r.replay_lag_bytes}")
    check("primary: replica severity is warning or critical with a 'behind' issue",
          r.severity in ("warning", "critical") and any("behind" in i for i in r.issues), f"{r.severity} {r.issues}")
    check("primary: overall severity not ok", pv.severity != "ok", pv.severity)
    check("standby: replay paused, backlog >= 100 MiB",
          sv.standby.replay_paused and sv.standby.replay_backlog_bytes >= 100 * MiB, str(sv.standby))
    check("standby: severity not ok and says replay is paused",
          sv.severity != "ok" and "replay is paused" in sv.standby.issues, f"{sv.severity} {sv.standby.issues}")
    wait_until(lambda: len(probe.sent) >= 1, 15, "a replication push for the lag")
    time.sleep(1.5)  # more polls: the same problem must not repeat
    check("alerts: exactly one push for the lag, naming the standby and bytes behind",
          len(probe.sent) == 1 and probe.sent[0][0] == "Replication warning on Lab primary"
          and "standby" in probe.sent[0][1] and "behind" in probe.sent[0][1], str(probe.sent))

    log("3. CAUGHT UP: resume replay")
    s.execute("SELECT pg_wal_replay_resume()")
    try:
        wait_until(lambda: fetch_replication(p).severity == "ok" and fetch_replication(s).severity == "ok", 60,
                   "both servers to report ok again")
    except Failure:
        pass
    pv, sv = fetch_replication(p), fetch_replication(s)
    check("primary: back to ok", pv.severity == "ok", f"{pv.severity} {[x.issues for x in pv.replicas]}")
    check("standby: back to ok, backlog 0, not paused",
          sv.severity == "ok" and sv.standby.replay_backlog_bytes == 0 and not sv.standby.replay_paused, str(sv.standby))
    time.sleep(1.5)
    check("alerts: recovery sends nothing new", len(probe.sent) == 1, str(probe.sent))

    log("4. SLOT: stop the standby; the slot goes inactive and holds WAL")
    standby.stop("fast")
    wait_until(lambda: slot(fetch_replication(p)) is not None and not slot(fetch_replication(p)).active, 30, "slot to go inactive")
    before = slot(fetch_replication(p)).retained_bytes
    p.execute("INSERT INTO lab_wal SELECT g, repeat('y', 200) FROM generate_series(1, 300000) g")
    pv = fetch_replication(p)
    sl = slot(pv)
    check("primary: no standbys connected", pv.replicas == [], str(pv.replicas))
    check("primary: slot inactive with a warning", not sl.active and sl.severity in ("warning", "critical")
          and "slot is inactive" in sl.issues, f"{sl.severity} {sl.issues}")
    check("primary: slot retained WAL grew by >= 50 MiB while inactive", sl.retained_bytes - before >= 50 * MiB,
          f"{before} -> {sl.retained_bytes}")
    check("primary: overall severity not ok", pv.severity != "ok", pv.severity)
    def pushes(text: str) -> list[tuple[str, str]]:
        return [x for x in probe.sent if text in x[1]]

    def missing_pushes() -> list[tuple[str, str]]:
        return [x for x in probe.sent if "not connected" in x[1] and STANDBY_NAME in x[1]]

    wait_until(lambda: bool(pushes("lab_slot")), 15, "a replication push for the inactive slot")
    check("alerts: the inactive slot is reported exactly once", len(pushes("lab_slot")) == 1 and "inactive" in pushes("lab_slot")[0][1],
          str(probe.sent))

    log("6. MISSING standby (expected by configuration)")
    view = apply_expected(fetch_replication(p), [STANDBY_NAME])
    check("view: the stopped standby is shown as missing at once, and the overall severity is critical",
          view.missing == [STANDBY_NAME] and view.severity == "critical", f"{view.missing} {view.severity}")
    wait_until(lambda: bool(missing_pushes()), 20, "a push for the missing standby (after the 2-poll grace period)")
    time.sleep(1.5)  # many more polls: the same problem must not repeat
    check("alerts: the missing standby is reported exactly once, as critical",
          len(missing_pushes()) == 1 and missing_pushes()[0][0] == "Replication critical on Lab primary", str(missing_pushes()))

    standby.start(STANDBY_OPTS)  # bring it back
    wait_until(lambda: any(r.state == "streaming" for r in fetch_replication(p).replicas), 40, "the standby to stream again")
    view = apply_expected(fetch_replication(p), [STANDBY_NAME])
    check("view: the returned standby is no longer missing", view.missing == [], str(view.missing))
    time.sleep(2)
    check("alerts: its return sends no further 'not connected' push", len(missing_pushes()) == 1, str(missing_pushes()))

    standby.stop("fast")  # and lose it again
    wait_until(lambda: len(missing_pushes()) == 2, 30, "a second 'not connected' push after it disappears again")
    time.sleep(1.5)
    check("alerts: it disappearing again alerts again, once", len(missing_pushes()) == 2, str(missing_pushes()))
    p.close()
    s.close()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pg-bin", help="directory with initdb, pg_ctl, pg_basebackup (default: auto-detect)")
    ap.add_argument("--dry-run", action="store_true", help="show the plan; create nothing")
    args = ap.parse_args(argv)

    pg_bin = find_pg_bin(args.pg_bin)
    if pg_bin is None:
        log("PostgreSQL binaries not found. Install PostgreSQL 14+ or pass --pg-bin DIR (or set PG_BIN).")
        return 2
    version = run([pg_bin / "initdb", "--version"]).strip()
    m = re.search(r"PostgreSQL\)\s*(\d+)", version)  # e.g. "initdb (PostgreSQL) 18.3 (Homebrew)"
    if m is None:
        log(f"Cannot read the PostgreSQL version from: {version!r}")
        return 2
    major = int(m.group(1))
    log(f"Using {version} from {pg_bin}")
    if major < 14:
        log("PostgreSQL 14 or newer is required.")
        return 2
    log("Plan: temp dir with a primary and a streaming standby on 127.0.0.1 (random ports, trust auth), a replication slot,")
    log("      ~400 MB of scratch WAL, then everything is stopped and deleted.")
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0

    tmp = Path(tempfile.mkdtemp(prefix="mobile-dba-repl-"))
    primary = Cluster(pg_bin, tmp / "primary", free_port(), tmp / "primary.log")
    standby = Cluster(pg_bin, tmp / "standby", free_port(), tmp / "standby.log")
    code = 0
    try:
        run([pg_bin / "initdb", "-D", primary.dir, "-A", "trust", "-U", "postgres"])
        primary.start()
        run([pg_bin / "pg_basebackup", "-h", "127.0.0.1", "-p", primary.port, "-U", "postgres", "-D", standby.dir,
             "-R", "-C", "-S", SLOT, "-X", "stream", "--checkpoint=fast"])
        standby.start(STANDBY_OPTS)
        log(f"primary :{primary.port}, standby :{standby.port}, slot {SLOT}")
        scenario(primary, standby, tmp)
    except (RuntimeError, OSError) as exc:
        log(f"Setup problem: {exc}")
        code = 2
    except (Failure, psycopg.Error) as exc:
        log(f"  FAIL  {exc}")
        results.append(("scenario completed", False))
    finally:
        if PROBE is not None:
            PROBE.stop()
        standby.stop("immediate")
        primary.stop("immediate")
        if tmp.name.startswith("mobile-dba-repl-"):  # only ever delete the directory we created
            shutil.rmtree(tmp, ignore_errors=True)
        log("Cleaned up the throwaway clusters.")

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
