from __future__ import annotations

from app.models import WaitEventRow, WaitSummary, WaitTypeGroup

CPU_TYPE = "CPU"
CPU_EVENT = "on CPU / running"

# One line per PostgreSQL wait_event_type: what it usually means for a DBA.
TYPE_HINTS = {
    "CPU": "No wait reported: running on CPU, or between waits.",
    "Lock": "Waiting for a heavyweight lock. Open the Tree tab to see who blocks whom.",
    "LWLock": "Internal contention (buffer mapping, WAL insert, lock manager...).",
    "IO": "Waiting on storage reads or writes.",
    "IPC": "Waiting on other processes (parallel workers, sync replication, ...).",
    "Client": "Waiting on the client over the network (ClientRead / ClientWrite).",
    "BufferPin": "Waiting for exclusive access to a buffer.",
    "Timeout": "Sleeping on purpose (pg_sleep, vacuum delay, ...).",
    "Extension": "Waiting inside an extension.",
    "Activity": "Background process idle in its main loop.",
}


def summarize(samples: list[list[tuple[str, str, int]]], interval_ms: int) -> WaitSummary:
    """Aggregate samples of (wait_type, wait_event, sessions). Pure, so it is unit-testable."""
    n = len(samples)
    totals: dict[tuple[str, str], int] = {}
    peaks: dict[tuple[str, str], int] = {}
    for sample in samples:
        for wtype, event, count in sample:
            key = (wtype, event)
            totals[key] = totals.get(key, 0) + count
            peaks[key] = max(peaks.get(key, 0), count)
    grand = sum(totals.values())

    def pct(x: int) -> float:
        return round(100 * x / grand, 1) if grand else 0.0

    by_type: dict[str, list[tuple[str, int]]] = {}
    for (wtype, event), total in totals.items():
        by_type.setdefault(wtype, []).append((event, total))

    groups = []
    for wtype, items in by_type.items():
        items.sort(key=lambda it: (-it[1], it[0]))
        type_total = sum(t for _, t in items)
        groups.append(
            WaitTypeGroup(
                wait_type=wtype,
                hint=TYPE_HINTS.get(wtype, "Other wait event."),
                avg_sessions=round(type_total / n, 2),
                percent=pct(type_total),
                events=[
                    WaitEventRow(
                        wait_type=wtype,
                        wait_event=event,
                        avg_sessions=round(total / n, 2),
                        peak_sessions=peaks[(wtype, event)],
                        percent=pct(total),
                    )
                    for event, total in items
                ],
            )
        )
    groups.sort(key=lambda g: (-g.avg_sessions, g.wait_type))
    return WaitSummary(
        samples=n,
        interval_ms=interval_ms,
        window_seconds=round((n - 1) * interval_ms / 1000, 2),
        avg_active_sessions=round(grand / n, 2) if n else 0.0,
        groups=groups,
    )
