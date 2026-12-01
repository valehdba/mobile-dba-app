"""Expected standbys: matching, the consecutive-poll grace period, config validation and the poller end to end."""
import asyncio
from pathlib import Path

import pytest
import yaml

from app.alerts import run_poller
from app.config import Target, load_targets
from app.db.replication import alert_items, apply_expected, build_status, confirm_missing
from app.devices import DeviceStore
from app.users import UserDirectory, hash_token


def replica(name="replica-1", client="10.0.0.2", **kw):
    base = {"name": name, "client": client, "state": "streaming", "sync_state": "async",
            "sent_lag_bytes": 0, "write_lag_bytes": 0, "flush_lag_bytes": 0, "replay_lag_bytes": 0,
            "write_lag_seconds": None, "flush_lag_seconds": None, "replay_lag_seconds": None}
    return {**base, **kw}


def status(*replicas):
    return build_status("primary", list(replicas), [], None)


def test_matching_by_name_or_client_address_case_insensitive():
    st = status(replica("Replica-1", "10.0.0.2"))
    assert apply_expected(st, ["replica-1"]).missing == []  # name, any case
    assert apply_expected(st, ["10.0.0.2"]).missing == []  # client address
    out = apply_expected(st, ["replica-1", "replica-2", "10.0.0.9", "replica-2"])
    assert out.missing == ["replica-2", "10.0.0.9"] and out.severity == "critical"  # de-duplicated, order kept


def test_no_expectation_or_all_present_leaves_status_untouched():
    st = status(replica())
    assert apply_expected(st, None) is st and apply_expected(st, []) is st
    assert apply_expected(st, ["replica-1"]) is st
    assert st.severity == "ok" and st.missing == []


def test_missing_makes_an_otherwise_healthy_status_critical_and_original_is_not_mutated():
    st = status()
    out = apply_expected(st, ["replica-1"])
    assert out.severity == "critical" and out.missing == ["replica-1"]
    assert st.severity == "ok" and st.missing == []


def test_confirm_missing_needs_consecutive_polls_and_resets_when_present():
    streaks: dict[str, int] = {}
    assert confirm_missing(streaks, ["a"], 3) == []  # 1st poll
    assert confirm_missing(streaks, ["a"], 3) == []  # 2nd
    assert confirm_missing(streaks, [], 3) == [] and streaks == {}  # back: counter cleared
    assert confirm_missing(streaks, ["a"], 3) == []  # starts again from 1
    assert confirm_missing(streaks, ["a"], 3) == [] and confirm_missing(streaks, ["a"], 3) == ["a"]  # 3rd in a row
    assert confirm_missing({}, ["x"], 1) == ["x"]  # polls=1: alert at once


def test_alert_items_missing_is_always_critical_and_uses_confirmed_list():
    st = apply_expected(status(), ["replica-1", "replica-2"])
    assert set(alert_items(st, "critical")) == {"missing:replica-1", "missing:replica-2"}
    assert alert_items(st, "warning")["missing:replica-1"] == ("critical", "standby replica-1 is not connected (expected)")
    assert set(alert_items(st, "critical", missing=["replica-2"])) == {"missing:replica-2"}  # only the confirmed one
    assert alert_items(st, "critical", missing=[]) == {}


def test_config_validation(tmp_path: Path):
    def load(extra: dict):
        p = tmp_path / "t.yaml"
        p.write_text(yaml.safe_dump({"targets": [{"id": "t", "name": "T", "user": "u", "password_env": "X", **extra}]}))
        return load_targets(str(p))

    t = load({"kind": "postgres", "expected_standbys": ["replica-1"], "standby_missing_polls": 3})["t"]
    assert t.expected_standbys == ["replica-1"] and t.standby_missing_polls == 3
    assert load({"kind": "postgres"})["t"].expected_standbys is None and load({"kind": "postgres"})["t"].standby_missing_polls == 2
    with pytest.raises(ValueError, match="only supported for postgres"):
        load({"kind": "oracle", "expected_standbys": ["x"]})
    with pytest.raises(ValueError, match="non-empty names"):
        load({"kind": "postgres", "expected_standbys": ["ok", " "]})
    with pytest.raises(ValueError, match="list of non-empty names"):
        load({"kind": "postgres", "expected_standbys": "replica-1"})
    with pytest.raises(ValueError, match=">= 1"):
        load({"kind": "postgres", "standby_missing_polls": 0})


class FakeApns:
    def __init__(self) -> None:
        self.sent: list[tuple[str, str]] = []

    async def send(self, token, sandbox, title, body, thread_id):
        self.sent.append((title, body))
        return True


def _rig(tmp_path: Path):
    (tmp_path / "users.yaml").write_text(yaml.safe_dump({"users": [
        {"name": "alice", "role": "viewer", "targets": ["*"], "token_sha256": hash_token("t")}]}))
    devices = DeviceStore(tmp_path / "devices.json")
    devices.add("aa" * 32, True, "alice")
    return devices, UserDirectory(tmp_path / "users.yaml"), FakeApns()


def test_poller_alerts_after_the_grace_period_once_and_again_after_recovery(tmp_path: Path):
    devices, directory, apns = _rig(tmp_path)
    target = Target(id="pg1", name="PG 1", kind="postgres", user="u", password_env="X", expected_standbys=["replica-1"],
                    standby_missing_polls=2)
    box = {"present": True}

    class Adapter:
        def replication_status(self):
            return status(replica()) if box["present"] else status()

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([target], lambda t: Adapter(), apns, devices, directory, interval=0.01))

        async def settle(expected: int) -> None:
            await asyncio.sleep(0.25)  # many polls
            assert len(apns.sent) == expected, apns.sent

        await settle(0)  # connected: nothing
        box["present"] = False
        await settle(1)  # missing for 2+ polls: one push
        await settle(1)  # still missing, many more polls: no repeat
        box["present"] = True
        await settle(1)  # back: silence
        box["present"] = False
        await settle(2)  # disappears again: alerts again
        task.cancel()

    asyncio.run(scenario())
    assert all(t == "Replication critical on PG 1" and b == "standby replica-1 is not connected (expected)" for t, b in apns.sent)


def test_poller_does_not_alert_on_a_blip_shorter_than_the_grace_period(tmp_path: Path):
    devices, directory, apns = _rig(tmp_path)
    target = Target(id="pg1", name="PG 1", kind="postgres", user="u", password_env="X", expected_standbys=["replica-1"],
                    standby_missing_polls=3)
    calls = {"n": 0}

    class Adapter:
        def replication_status(self):
            calls["n"] += 1
            n = calls["n"]
            return status() if n in (2, 3) else status(replica())  # missing for exactly 2 polls, then present for good

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([target], lambda t: Adapter(), apns, devices, directory, interval=0.01))
        await asyncio.sleep(0.3)
        task.cancel()

    asyncio.run(scenario())
    assert calls["n"] > 10 and apns.sent == []  # 2 misses < 3 required: a reconnect blip pages nobody


def test_failed_polls_neither_count_as_misses_nor_reset_the_streak(tmp_path: Path):
    devices, directory, apns = _rig(tmp_path)
    target = Target(id="pg1", name="PG 1", kind="postgres", user="u", password_env="X", expected_standbys=["replica-1"],
                    standby_missing_polls=2)
    calls = {"n": 0}

    class Adapter:
        def replication_status(self):
            calls["n"] += 1
            if calls["n"] == 2:
                raise ConnectionError("db unreachable")  # an outage in the middle of the streak
            return status()  # missing on every successful poll

    async def scenario() -> None:
        task = asyncio.create_task(run_poller([target], lambda t: Adapter(), apns, devices, directory, interval=0.01))
        await asyncio.sleep(0.2)
        task.cancel()

    asyncio.run(scenario())
    assert len(apns.sent) == 1  # poll 1 missing (streak 1), poll 2 failed (ignored), poll 3 missing (streak 2) -> alert
