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


def _b(id: str, dur: float = 0, blocked_by: list[str] | None = None) -> DBSession:
    return DBSession(id=id, state="active", duration_seconds=dur, blocked_by=blocked_by or [])


def test_lock_tree_nesting_counts_and_order():
    from app.db.base import build_lock_tree

    rows = [_b("1", 500), _b("2", 90, ["1"]), _b("3", 80, ["2"]), _b("4", 70, ["1"]), _b("9", 999)]
    (root,) = build_lock_tree(rows)  # 9 is neither blocked nor blocking: not in the tree
    assert root.session.id == "1" and root.descendants == 3 and root.max_wait_seconds == 90
    assert [c.session.id for c in root.children] == ["2", "4"]  # bigger subtree first
    assert [c.session.id for c in root.children[0].children] == ["3"]
    assert root.children[0].descendants == 1 and root.cycle is False


def test_lock_tree_multi_blocker_goes_under_first_and_forest_sorted():
    from app.db.base import build_lock_tree

    rows = [_b("1"), _b("2"), _b("5", 60, ["2", "1"]), _b("6", 30, ["1"]), _b("7", 20, ["1"])]
    roots = build_lock_tree(rows)
    assert [r.session.id for r in roots] == ["1", "2"]  # 1 has two victims, 2 has one
    assert [c.session.id for c in roots[1].children] == ["5"]
    assert roots[1].children[0].session.blocked_by == ["2", "1"]  # all blockers still reported


def test_lock_tree_unseen_blocker_becomes_stub_root():
    from app.db.base import build_lock_tree

    (root,) = build_lock_tree([_b("2", 100, ["999"])])
    assert root.session.id == "999" and root.session.state == "not visible" and root.descendants == 1


def test_lock_tree_cycle_is_flagged_and_terminates():
    from app.db.base import build_lock_tree

    roots = build_lock_tree([_b("1", 50, ["2"]), _b("2", 100, ["1"]), _b("3", 10, ["2"])])
    assert len(roots) == 1 and roots[0].cycle is True
    assert roots[0].session.id == "2"  # longest waiter promoted
    assert roots[0].descendants == 2  # 1 and 3; the edge back to the root is not followed
