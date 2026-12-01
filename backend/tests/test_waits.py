import pytest

from app.db.waits import summarize


def test_summarize_groups_percentages_and_peaks():
    samples = [
        [("Lock", "transactionid", 3), ("CPU", "on CPU / running", 1)],
        [("Lock", "transactionid", 1), ("IO", "DataFileRead", 2), ("CPU", "on CPU / running", 1)],
    ]
    s = summarize(samples, 200)
    assert (s.samples, s.interval_ms, s.window_seconds, s.avg_active_sessions) == (2, 200, 0.2, 4.0)  # 8 / 2
    # Lock averages 2.0; CPU and IO tie at 1.0, and ties break alphabetically.
    assert [g.wait_type for g in s.groups] == ["Lock", "CPU", "IO"]
    lock = s.groups[0]
    assert (lock.avg_sessions, lock.percent) == (2.0, 50.0)  # 4 of 8 session-samples
    assert lock.events[0].peak_sessions == 3 and lock.events[0].avg_sessions == 2.0
    assert "Tree" in lock.hint
    assert round(sum(g.percent for g in s.groups), 1) == 100.0


def test_summarize_empty_when_nothing_is_active():
    s = summarize([[], [], []], 100)
    assert s.avg_active_sessions == 0.0 and s.groups == []


def test_unknown_wait_type_gets_generic_hint_and_events_sorted():
    s = summarize([[("Weird", "b", 1), ("Weird", "a", 1)]], 50)
    assert s.groups[0].hint == "Other wait event." and [e.wait_event for e in s.groups[0].events] == ["a", "b"]
