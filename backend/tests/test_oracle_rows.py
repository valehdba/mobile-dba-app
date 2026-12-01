"""The Oracle adapter's row mapping and the lock tree on top of it, without needing an Oracle server."""
from app.db.base import build_lock_tree
from app.db.oracle import sessions_from_rows


def row(sid, serial, status="ACTIVE", wait_class="Application", event="enq: UL - contention",
        last_call_et=0, blocking=None, blocking_serial=None, user="APP", sql_text=None):
    return {"sid": sid, "serial": serial, "username": user, "status": status, "machine": "host1",
            "program": "sqlplus@host1", "event": event, "wait_class": wait_class,
            "last_call_et": last_call_et, "sql_text": sql_text,
            "blocking_session": blocking, "blocking_serial": blocking_serial}


ROWS = [
    row(11, 101, "INACTIVE", "Idle", "SQL*Net message from client", 600),  # S1: holds the lock, idle
    row(12, 102, last_call_et=300, blocking=11, blocking_serial=101),  # S2 waits on S1
    row(13, 103, last_call_et=200, blocking=12, blocking_serial=102),  # S3 waits on S2
    row(14, 104, last_call_et=100, blocking=11, blocking_serial=101, sql_text="SELECT secret FROM t"),  # S4 waits on S1
    row(15, 105, "INACTIVE", "Idle", "SQL*Net message from client", 50),  # unrelated
]


def test_row_mapping():
    by_id = {s.id: s for s in sessions_from_rows(ROWS)}
    s1, s2, s4 = by_id["11,101"], by_id["12,102"], by_id["14,104"]
    assert s1.state == "inactive" and s1.wait_event is None  # Idle wait class is not a wait
    assert s2.state == "active" and s2.wait_event == "enq: UL - contention"
    assert s2.blocked_by == ["11,101"] and s1.blocking == ["12,102", "14,104"]
    assert s2.duration_seconds == 300.0 and s4.query == "SELECT secret FROM t"
    assert by_id["15,105"].blocked_by == [] and by_id["15,105"].blocking == []


def test_missing_blocker_serial_is_not_reported_as_blocked():
    (s,) = sessions_from_rows([row(12, 102, blocking=11, blocking_serial=None)])
    assert s.blocked_by == []  # blocker vanished between the join's two reads


def test_lock_tree_from_oracle_rows_matches_the_pileup_shape():
    (root,) = build_lock_tree(sessions_from_rows(ROWS))
    assert root.session.id == "11,101" and root.descendants == 3
    assert [c.session.id for c in root.children] == ["12,102", "14,104"]
    assert [c.session.id for c in root.children[0].children] == ["13,103"]
