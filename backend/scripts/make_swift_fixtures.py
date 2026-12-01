#!/usr/bin/env python3
"""Generate the cross-language test cases for the iOS app's direct-access port.

The app can talk to databases without the gateway, which means the gateway's Python logic (lock tree, filters, wait summary,
replication severity, Oracle row mapping) exists a second time in Swift. This script runs the REAL Python functions over
seeded random inputs and writes inputs and outputs to ios/MobileDBATests/Fixtures/analysis_cases.json; the Swift tests
(AnalysisEquivalenceTests) feed the same inputs to the Swift port and require identical output.

    cd backend && .venv/bin/python scripts/make_swift_fixtures.py        # rewrites the fixture; commit it with the logic change
"""
from __future__ import annotations

import json
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.db.base import build_lock_tree, filter_blocking, filter_long_running, link_blockers  # noqa: E402
from app.db.oracle import sessions_from_rows, statements_from_rows  # noqa: E402
from app.db.replication import build_status  # noqa: E402
from app.db.waits import summarize  # noqa: E402
from app.models import DBSession  # noqa: E402

SEED = 20261201
OUT = Path(__file__).resolve().parents[2] / "ios" / "MobileDBATests" / "Fixtures" / "analysis_cases.json"
rng = random.Random(SEED)

STATES = [None, "active", "idle", "idle in transaction", "ACTIVE", "Idle In Transaction", "inactive", "killed"]
DURATIONS = [None, 0, 0, 5, 10, 10, 10.5, 30, 59.9, 60, 60, 100, 100, 250.25, 3600]  # ties and Nones on purpose


def session_dict(i: str, pool: list[str]) -> dict:
    blockers = rng.sample(pool, min(rng.choice([0, 0, 0, 1, 1, 2]), len(pool)))
    return {"id": i, "user": rng.choice([None, "app", "etl", "report"]), "database": rng.choice([None, "db1"]),
            "application": rng.choice([None, "orders-api"]), "client": rng.choice([None, "10.0.0.1"]),
            "state": rng.choice(STATES), "wait_event": rng.choice([None, "Lock:relation"]),
            "duration_seconds": rng.choice(DURATIONS), "query": rng.choice([None, "SELECT 1"]),
            "blocked_by": [b for b in blockers if b != i], "blocking": []}


def random_sessions() -> list[dict]:
    n = rng.randint(0, 14)
    ids = [str(x) for x in rng.sample(range(1, 40), n)]
    pool = ids + [str(rng.randint(100, 120)) for _ in range(rng.choice([0, 0, 2]))]  # some blockers we cannot see
    return [session_dict(i, [p for p in pool if p != i]) for i in ids]


def dump(x):
    return x.model_dump(mode="json")


def sessions_cases() -> list[dict]:
    cases = []
    hand = [  # the structures the lock tree is known for: chain, two branches, stub root, deadlock cycle
        [{**session_dict("1", []), "duration_seconds": 500}, {**session_dict("2", []), "blocked_by": ["1"], "duration_seconds": 90},
         {**session_dict("3", []), "blocked_by": ["2"], "duration_seconds": 80}, {**session_dict("4", []), "blocked_by": ["1"], "duration_seconds": 70}],
        [{**session_dict("2", []), "blocked_by": ["999"], "duration_seconds": 100}],
        [{**session_dict("1", []), "blocked_by": ["2"], "duration_seconds": 50}, {**session_dict("2", []), "blocked_by": ["1"], "duration_seconds": 100},
         {**session_dict("3", []), "blocked_by": ["2"], "duration_seconds": 10}],
        [],
    ]
    for sessions in hand + [random_sessions() for _ in range(160)]:
        fresh = lambda: [DBSession(**s) for s in sessions]  # the functions mutate their input, so each gets its own copy
        case = {"sessions": sessions,
                "linked": [dump(s) for s in link_blockers(fresh())],
                "lock_tree": [dump(n) for n in build_lock_tree(fresh())],
                "blocking": [dump(s) for s in filter_blocking(fresh())],
                "long_running": {str(m): [dump(s) for s in filter_long_running(fresh(), m)] for m in (0, 30, 60)}}
        cases.append(case)
    return cases


def waits_cases() -> list[dict]:
    types = {"Lock": ["relation", "transactionid", "advisory"], "IO": ["DataFileRead", "BuffileWrite"], "LWLock": ["WALWrite"],
             "Timeout": ["PgSleep"], "CPU": ["on CPU / running"], "Weird": ["b", "a"], "Client": ["ClientRead"]}
    cases = []
    for _ in range(80):
        samples = []
        for _ in range(rng.randint(1, 8)):
            sample = []
            for t in rng.sample(list(types), rng.randint(0, 4)):
                for e in rng.sample(types[t], rng.randint(1, len(types[t]))):
                    sample.append([t, e, rng.randint(1, 6)])
            samples.append(sample)
        interval = rng.choice([50, 100, 200, 1000])
        cases.append({"samples": samples, "interval_ms": interval,
                      "expected": dump(summarize([[tuple(x) for x in s] for s in samples], interval))})
    return cases


def replication_cases() -> list[dict]:
    GiB, MiB = 2**30, 2**20
    sizes = [None, 0, 5 * MiB, 99 * MiB, 100 * MiB, 150 * MiB, GiB - 1, GiB, 2 * GiB, 10 * GiB, 11 * GiB]
    secs = [None, 0.001, 0.5, 9.99, 10, 25.5, 59.9, 60, 75, 3000]
    cases = []
    for n in range(160):
        calm = n % 2 == 0  # half the cases are mostly healthy, so the ok / warning boundaries get exercised too
        sizes_, secs_ = ([None, 0, 5 * MiB, 50 * MiB], [None, 0.001, 0.5, 5]) if calm else (sizes, secs)
        replicas = [{"name": rng.choice(["replica-1", "standby2", ""]), "client": rng.choice([None, "10.0.0.2", "10.0.0.3"]),
                     "state": rng.choice(["streaming"] * 6 + ["catchup", "startup", "backup", None]) if calm else rng.choice(["streaming", "catchup", "startup", "backup", None]),
                     "sync_state": rng.choice(["async", "sync", None]),
                     "sent_lag_bytes": rng.choice(sizes_), "write_lag_bytes": rng.choice(sizes_), "flush_lag_bytes": rng.choice(sizes_),
                     "replay_lag_bytes": rng.choice(sizes_), "write_lag_seconds": rng.choice(secs_), "flush_lag_seconds": rng.choice(secs_),
                     "replay_lag_seconds": rng.choice(secs_)} for _ in range(rng.randint(0, 3))]
        slots = [{"slot_name": f"slot{i}", "slot_type": rng.choice(["physical", "logical"]), "active": rng.random() < (0.95 if calm else 0.6),
                  "retained_bytes": rng.choice(sizes_), "wal_status": rng.choice([None, "reserved", "reserved", "extended"] if calm else [None, "reserved", "extended", "unreserved", "lost"]),
                  "safe_wal_size": rng.choice(sizes)} for i in range(rng.randint(0, 3))]
        standby = None
        if rng.random() < 0.5:
            standby = {"receiver_status": rng.choice(["streaming"] * 5 + ["stopping", None]) if calm else rng.choice(["streaming", "stopping", None]),
                       "sender_host": rng.choice([None, "10.0.0.1"]),
                       "replay_lag_seconds": rng.choice(secs_), "last_replay_age_seconds": rng.choice(secs),
                       "replay_backlog_bytes": rng.choice(sizes_), "replay_paused": rng.random() < (0.05 if calm else 0.3)}
        role = "standby" if standby else "primary"
        cases.append({"role": role, "replicas": replicas, "slots": slots, "standby": standby,
                      "expected": dump(build_status(role, [dict(r) for r in replicas], [dict(s) for s in slots], dict(standby) if standby else None))})
    return cases


def oracle_cases() -> list[dict]:
    cases = []
    for _ in range(60):
        sessions = []
        sids = rng.sample(range(1, 400), rng.randint(0, 10))
        for sid in sids:
            blocker = rng.choice([None, None] + sids)
            sessions.append({"sid": sid, "serial": rng.randint(1, 60000), "username": rng.choice([None, "APP", "ETL"]),
                             "status": rng.choice([None, "ACTIVE", "INACTIVE", "KILLED"]), "machine": rng.choice([None, "host1"]),
                             "program": rng.choice([None, "sqlplus@host1"]), "event": rng.choice([None, "enq: UL - contention", "SQL*Net message from client"]),
                             "wait_class": rng.choice([None, "Idle", "Application", "User I/O"]), "last_call_et": rng.choice([None, 0, 5, 300, 7200]),
                             "sql_text": rng.choice([None, "", "SELECT 1 FROM dual"]),
                             "blocking_session": blocker if blocker != sid else None, "blocking_serial": None})
        by_sid = {s["sid"]: s for s in sessions}
        for s in sessions:  # a blocker's serial is known when it is in the list, sometimes missing (the join found nothing)
            if s["blocking_session"] in by_sid and rng.random() < 0.85:
                s["blocking_serial"] = by_sid[s["blocking_session"]]["serial"]
        stmts = []
        for k in range(rng.randint(0, 8)):
            stmts.append({"sql_id": f"sql{k}", "sql_text": rng.choice([None, "SELECT 1"]),
                          "executions": rng.choice([None, 0, 1, 3, 400]), "elapsed_time": rng.choice([None, 0, 1500, 5_000_000]),
                          "cpu_time": rng.choice([None, 0, 2_000_000]), "buffer_gets": rng.choice([None, 0, 1000, 5]),
                          "disk_reads": rng.choice([None, 0, 100, 900, 5000]), "rows_processed": rng.choice([None, 0, 500, 600000]),
                          "elapsed_share": rng.choice([None, 0, 0.25, 0.9])})
        block = rng.choice([8192, 16384])
        schemas = {f"sql{k}": rng.choice(["APP", "ETL"]) for k in range(8) if rng.random() < 0.7}
        py_rows = [dict(s) for s in sessions]
        cases.append({"sessions": sessions, "expected_sessions": [dump(s) for s in sessions_from_rows(py_rows)],
                      "statements": stmts, "block_size": block, "schemas": schemas,
                      "expected_statements": [dump(s) for s in statements_from_rows([dict(x) for x in stmts], block, schemas)]})
    return cases


def main() -> int:
    data = {"seed": SEED, "sessions": sessions_cases(), "waits": waits_cases(), "replication": replication_cases(), "oracle": oracle_cases()}
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, sort_keys=True, separators=(",", ":")))
    print(f"wrote {OUT.relative_to(OUT.parents[3])}: {len(data['sessions'])} session cases, {len(data['waits'])} wait, "
          f"{len(data['replication'])} replication, {len(data['oracle'])} oracle ({OUT.stat().st_size // 1024} KiB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
