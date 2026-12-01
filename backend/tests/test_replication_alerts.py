import asyncio
from pathlib import Path

import pytest
import yaml

from app.alerts import replication_text, run_poller
from app.config import Target, load_targets
from app.db.replication import alert_items, build_status, new_alerts
from app.devices import DeviceStore
from app.users import UserDirectory, hash_token

MiB, GiB = 2**20, 2**30


def replica(**kw):
    base = {"name": "standby1", "client": "10.0.0.2", "state": "streaming", "sync_state": "async",
            "sent_lag_bytes": 0, "write_lag_bytes": 0, "flush_lag_bytes": 0, "replay_lag_bytes": 0,
            "write_lag_seconds": None, "flush_lag_seconds": None, "replay_lag_seconds": None}
    return {**base, **kw}


def slot(**kw):
    return {**{"slot_name": "s1", "slot_type": "physical", "active": True, "retained_bytes": MiB,
               "wal_status": "reserved", "safe_wal_size": None}, **kw}


def status(replicas=(), slots=()):
    return build_status("primary", list(replicas), list(slots), None)


TARGET = Target(id="pg1", name="PG 1", kind="postgres", user="u", password_env="X", alert_replication="warning")


def test_alert_items_respects_minimum_severity():
    st = status([replica(replay_lag_bytes=200 * MiB)], [slot(active=False)])  # replica warning, slot warning
    assert set(alert_items(st, "warning")) == {"replica:standby1|10.0.0.2", "slot:s1"}
    assert alert_items(st, "critical") == {}
    crit = status([replica(replay_lag_bytes=2 * GiB)])
    assert list(alert_items(crit, "critical")) == ["replica:standby1|10.0.0.2"]
    assert alert_items(status([replica()], [slot()]), "warning") == {}  # healthy: nothing to say


def test_new_alerts_first_seen_escalation_hysteresis_and_resolution():
    w = {"k": ("warning", "w")}
    c = {"k": ("critical", "c")}
    fresh, seen = new_alerts(w, {})
    assert [f[0] for f in fresh] == ["k"] and seen == {"k": "warning"}
    fresh, seen = new_alerts(w, seen)
    assert fresh == []  # same problem: no repeat
    fresh, seen = new_alerts(c, seen)
    assert [f[1] for f in fresh] == ["critical"] and seen == {"k": "critical"}  # escalation alerts
    fresh, seen = new_alerts(w, seen)
    assert fresh == [] and seen == {"k": "critical"}  # warning<->critical flapping stays quiet
    fresh, seen = new_alerts({}, seen)
    assert fresh == [] and seen == {}  # resolved
    fresh, _ = new_alerts(w, seen)
    assert len(fresh) == 1  # recurrence alerts again


def test_text_single_multiple_and_truncation():
    one = [("slot:s1", "critical", "slot s1: slot is inactive; retains 2.0 GiB of WAL")]
    assert replication_text(TARGET, one) == ("Replication critical on PG 1", "slot s1: slot is inactive; retains 2.0 GiB of WAL")
    many = [("a", "warning", "standby a: 150.0 MiB behind"), ("b", "critical", "slot b: slot is inactive")]
    title, body = replication_text(TARGET, many)
    assert title == "Replication critical on PG 1"  # worst severity wins
    assert body == "2 problems: slot b: slot is inactive | standby a: 150.0 MiB behind"  # worst listed first
    _, long_body = replication_text(TARGET, [(f"k{i}", "warning", "x" * 50) for i in range(10)])
    assert len(long_body) == 200 and long_body.endswith("…")


def test_config_validation(tmp_path: Path):
    def load(extra: dict):
        p = tmp_path / "t.yaml"
        p.write_text(yaml.safe_dump({"targets": [{"id": "t", "name": "T", "user": "u", "password_env": "X", **extra}]}))
        return load_targets(str(p))

    assert load({"kind": "postgres", "alert_replication": "critical"})["t"].alert_replication == "critical"
    with pytest.raises(ValueError, match="warning' or 'critical"):
        load({"kind": "postgres", "alert_replication": "high"})
    with pytest.raises(ValueError, match="only supported for postgres"):
        load({"kind": "oracle", "alert_replication": "warning"})


class FakeApns:
    def __init__(self) -> None:
        self.sent: list[tuple[str, str, str]] = []

    async def send(self, token, sandbox, title, body, thread_id):
        self.sent.append((title, body, thread_id))
        return True


def test_poller_end_to_end_dedupes_escalates_and_realerts(tmp_path: Path):
    """run_poller with a fake adapter and fake APNs: state carries across polls."""
    (tmp_path / "users.yaml").write_text(yaml.safe_dump({"users": [
        {"name": "alice", "role": "viewer", "targets": ["pg1"], "token_sha256": hash_token("t")},
        {"name": "bob", "role": "viewer", "targets": ["other"], "token_sha256": hash_token("u")}]}))
    devices = DeviceStore(tmp_path / "devices.json")
    devices.add("aa" * 32, True, "alice")
    devices.add("bb" * 32, True, "bob")  # may not see pg1: must never be pushed
    apns, box = FakeApns(), {"status": status()}

    class Adapter:
        def replication_status(self):
            return box["status"]

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([TARGET], lambda t: Adapter(), apns, devices,
                                              UserDirectory(tmp_path / "users.yaml"), interval=0.01))

        async def settle(expected: int) -> None:
            await asyncio.sleep(0.25)  # many polls
            assert len(apns.sent) == expected, apns.sent

        await settle(0)  # healthy
        box["status"] = status([replica(replay_lag_bytes=200 * MiB)])
        await settle(1)  # new warning
        await settle(1)  # same warning, many more polls: no repeat
        box["status"] = status([replica(replay_lag_bytes=2 * GiB)])
        await settle(2)  # escalated
        box["status"] = status()
        await settle(2)  # resolved: silence
        box["status"] = status([], [slot(active=False)])
        await settle(3)  # recurrence on a different item
        task.cancel()

    asyncio.run(scenario())
    assert [s[0] for s in apns.sent] == ["Replication warning on PG 1", "Replication critical on PG 1", "Replication warning on PG 1"]
    assert all(s[2] == "pg1" for s in apns.sent)
    assert "standby standby1" in apns.sent[0][1] and "behind" in apns.sent[0][1]
    assert "slot s1" in apns.sent[2][1]
    assert len(apns.sent) == 3  # one device per push (bob excluded): 3 pushes, not 6


def test_poller_failed_poll_is_not_a_recovery(tmp_path: Path):
    (tmp_path / "users.yaml").write_text(yaml.safe_dump({"users": [
        {"name": "alice", "role": "viewer", "targets": ["*"], "token_sha256": hash_token("t")}]}))
    devices = DeviceStore(tmp_path / "devices.json")
    devices.add("aa" * 32, False, "alice")
    apns = FakeApns()
    box = {"mode": "bad"}

    class Adapter:
        def replication_status(self):
            if box["mode"] == "down":
                raise ConnectionError("db unreachable")
            return status([replica(replay_lag_bytes=200 * MiB)])

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([TARGET], lambda t: Adapter(), apns, devices,
                                              UserDirectory(tmp_path / "users.yaml"), interval=0.01))
        await asyncio.sleep(0.2)
        box["mode"] = "down"  # outage while the problem persists...
        await asyncio.sleep(0.2)
        box["mode"] = "bad"  # ...then the same problem is still there
        await asyncio.sleep(0.2)
        task.cancel()

    asyncio.run(scenario())
    assert len(apns.sent) == 1  # the outage must not make the standing problem look new again


def test_poller_still_handles_blocking_and_long_running_after_refactor(tmp_path: Path):
    """Regression guard: the session-based alerts share run_poller with replication."""
    from app.models import DBSession

    (tmp_path / "users.yaml").write_text(yaml.safe_dump({"users": [
        {"name": "alice", "role": "viewer", "targets": ["*"], "token_sha256": hash_token("t")}]}))
    devices = DeviceStore(tmp_path / "devices.json")
    devices.add("aa" * 32, False, "alice")
    apns = FakeApns()
    target = Target(id="pg1", name="PG 1", kind="postgres", user="u", password_env="X",
                    alert_blocking_seconds=30, alert_long_running_seconds=600)
    box = {"rows": []}

    class Adapter:
        def list_sessions(self):
            return box["rows"]

        def replication_status(self):  # not configured on this target: must never be called
            raise AssertionError("replication polled without alert_replication")

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([target], lambda t: Adapter(), apns, devices,
                                              UserDirectory(tmp_path / "users.yaml"), interval=0.01))
        await asyncio.sleep(0.15)
        assert apns.sent == []
        box["rows"] = [DBSession(id="1", user="app", state="idle in transaction", duration_seconds=900),
                       DBSession(id="2", user="etl", state="active", duration_seconds=90, blocked_by=["1"])]
        await asyncio.sleep(0.3)
        task.cancel()

    asyncio.run(scenario())
    titles = sorted(s[0] for s in apns.sent)
    assert titles == ["Blocking on PG 1", "Long-running on PG 1"], apns.sent  # one each, no repeats
