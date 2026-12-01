from app.db.base import filter_blocking, filter_long_running
from app.models import DBSession


def _s(id: str, state: str = "active", dur: float = 0, blocked_by: list[str] | None = None):
    return DBSession(id=id, state=state, duration_seconds=dur, blocked_by=blocked_by or [])


def test_long_running_filters_and_sorts():
    rows = [_s("1", dur=5), _s("2", dur=120), _s("3", "idle", 999), _s("4", "idle in transaction", 300)]
    assert [s.id for s in filter_long_running(rows, 60)] == ["4", "2"]


def test_blocking_chain_blockers_first():
    rows = [_s("10", dur=50, blocked_by=["20"]), _s("20", "idle in transaction", 400), _s("30")]
    out = filter_blocking(rows)
    assert [s.id for s in out] == ["20", "10"]
    assert out[0].blocking == ["10"]
