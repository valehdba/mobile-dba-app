from pathlib import Path

from app.alerts import alert_text, find_block_groups, fmt_duration
from app.config import Target
from app.devices import DeviceStore
from app.models import DBSession


def _s(id: str, dur: float = 0, blocked_by: list[str] | None = None, user: str | None = None):
    return DBSession(id=id, state="active", duration_seconds=dur, blocked_by=blocked_by or [], user=user)


def test_groups_by_root_blocker_through_chain():
    # 3 waits on 2, 2 waits on 1 (root). 4 waits on 1.
    rows = [_s("1", user="app"), _s("2", 90, ["1"]), _s("3", 80, ["2"]), _s("4", 70, ["1"])]
    groups = find_block_groups(rows, min_wait=60)
    assert len(groups) == 1
    assert groups[0].root.id == "1"
    assert {v.id for v in groups[0].victims} == {"2", "3", "4"}
    assert groups[0].max_wait == 90


def test_threshold_ignores_short_waits():
    rows = [_s("1"), _s("2", 5, ["1"])]
    assert find_block_groups(rows, min_wait=30) == []


def test_unknown_blocker_gets_stub_root():
    groups = find_block_groups([_s("2", 100, ["999"])], min_wait=30)
    assert groups[0].root.id == "999"


def test_cycle_does_not_hang():
    rows = [_s("1", 100, ["2"]), _s("2", 100, ["1"])]
    assert len(find_block_groups(rows, min_wait=30)) >= 1


def test_alert_text_has_no_sql():
    t = Target(id="t", name="PG prod", kind="postgres", user="u", password_env="X")
    rows = [_s("1", user="app"), _s("2", 125, ["1"])]
    rows[1].query = "SELECT secret FROM customers"
    title, body = alert_text(t, find_block_groups(rows, 30)[0])
    assert "secret" not in title + body
    assert body == "Session #1 (app) blocks 1 session, longest wait 2m 5s"


def test_fmt_duration():
    assert (fmt_duration(5), fmt_duration(125), fmt_duration(3700)) == ("5s", "2m 5s", "1h 1m")


def test_device_store_roundtrip(tmp_path: Path):
    p = tmp_path / "devices.json"
    DeviceStore(p).add("AB" * 32, True)
    store = DeviceStore(p)
    assert store.all() == [("ab" * 32, True)]
    store.remove("AB" * 32)
    assert DeviceStore(p).all() == []
