from __future__ import annotations

from app.fmt import fmt_duration
from app.models import ReplicaInfo, ReplicationStatus, Severity, SlotInfo, StandbyInfo

# Fixed thresholds. Replay lag in seconds / bytes, and WAL retained by a replication slot.
WARN_SECONDS, CRIT_SECONDS = 10, 60
WARN_BYTES, CRIT_BYTES = 100 * 2**20, 2**30  # 100 MiB / 1 GiB
SLOT_WARN_BYTES, SLOT_CRIT_BYTES = 2**30, 10 * 2**30  # 1 GiB / 10 GiB

_ORDER: dict[str, int] = {"ok": 0, "warning": 1, "critical": 2}


def worst(severities: list[str]) -> Severity:
    return max(severities, key=_ORDER.__getitem__, default="ok")  # type: ignore[return-value]


def fmt_bytes(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(n) < 1024 or unit == "GiB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} GiB"


def lag_severity(seconds: float | None, nbytes: int | None) -> tuple[Severity, list[str]]:
    sev: Severity = "ok"
    issues: list[str] = []
    if seconds is not None and seconds >= WARN_SECONDS:
        sev = "critical" if seconds >= CRIT_SECONDS else "warning"
        issues.append(f"replay lag {fmt_duration(seconds)}")
    if nbytes is not None and nbytes >= WARN_BYTES:
        sev = worst([sev, "critical" if nbytes >= CRIT_BYTES else "warning"])
        issues.append(f"{fmt_bytes(nbytes)} behind")
    return sev, issues


def assess_replica(r: dict) -> tuple[Severity, list[str]]:
    sev: Severity = "ok"
    issues: list[str] = []
    if r.get("state") != "streaming":
        sev = "warning"
        issues.append(f"state is {r.get('state')}, not streaming")
    seconds = max((r[k] for k in ("write_lag_seconds", "flush_lag_seconds", "replay_lag_seconds") if r.get(k) is not None), default=None)
    lag_sev, lag_issues = lag_severity(seconds, r.get("replay_lag_bytes"))
    return worst([sev, lag_sev]), issues + lag_issues


def assess_slot(r: dict) -> tuple[Severity, list[str]]:
    sev: Severity = "ok"
    issues: list[str] = []
    retained = r.get("retained_bytes")
    if not r["active"]:
        sev = "warning"
        issues.append("slot is inactive")
    if retained is not None and retained >= SLOT_WARN_BYTES:
        big = retained >= SLOT_CRIT_BYTES or not r["active"]  # an inactive slot hoarding WAL is the dangerous case
        sev = worst([sev, "critical" if big else "warning"])
        issues.append(f"retains {fmt_bytes(retained)} of WAL")
    if r.get("wal_status") == "lost":
        sev = "critical"
        issues.append("WAL the slot needs has been removed")
    elif r.get("wal_status") == "unreserved":
        sev = worst([sev, "warning"])
        issues.append("WAL for this slot may be removed at the next checkpoint")
    return sev, issues


def assess_standby(r: dict) -> tuple[Severity, list[str]]:
    sevs: list[str] = []
    issues: list[str] = []
    if r.get("receiver_status") is None:
        sevs.append("warning")
        issues.append("no WAL receiver running (archive recovery or disconnected)")
    elif r["receiver_status"] != "streaming":
        sevs.append("warning")
        issues.append(f"WAL receiver is {r['receiver_status']}")
    if r.get("replay_paused"):
        sevs.append("warning")
        issues.append("replay is paused")
    lag_sev, lag_issues = lag_severity(r.get("replay_lag_seconds"), r.get("replay_backlog_bytes"))
    return worst(sevs + [lag_sev]), issues + lag_issues


def rank(severity: str) -> int:
    return _ORDER[severity]


def apply_expected(status: ReplicationStatus, expected: list[str] | None) -> ReplicationStatus:
    """Mark expected standbys that are not connected. A standby matches by application_name or client address
    (case-insensitive). Missing ones make the overall severity critical. Returns a new status."""
    if not expected:
        return status
    seen = {x.lower() for r in status.replicas for x in (r.name, r.client) if x}
    missing: list[str] = []
    for name in expected:
        if name.strip().lower() not in seen and name not in missing:
            missing.append(name)
    if not missing:
        return status
    return status.model_copy(update={"missing": missing, "severity": worst([status.severity, "critical"])})


def confirm_missing(streaks: dict[str, int], missing: list[str], polls: int) -> list[str]:
    """Update consecutive-miss counters in place and return the names missing for at least `polls` polls in a row.
    A name that is present again drops out, so the next disappearance starts counting from zero."""
    for name in [n for n in streaks if n not in missing]:
        del streaks[name]
    for name in missing:
        streaks[name] = streaks.get(name, 0) + 1
    return [n for n in missing if streaks[n] >= polls]


def alert_items(status: ReplicationStatus, min_severity: str, missing: list[str] | None = None) -> dict[str, tuple[str, str]]:
    """Problems worth a push: {key: (severity, description)} for items at or above `min_severity`.

    `missing` overrides which missing standbys count (the poller passes only those confirmed over several polls);
    a missing standby is always critical."""
    floor = max(rank(min_severity), 1)  # an "ok" item is never a problem
    out: dict[str, tuple[str, str]] = {}
    for name in status.missing if missing is None else missing:
        out[f"missing:{name}"] = ("critical", f"standby {name} is not connected (expected)")
    for r in status.replicas:
        if rank(r.severity) >= floor:
            label = r.name or r.client or "unnamed"
            out[f"replica:{r.name}|{r.client}"] = (r.severity, f"standby {label}: " + "; ".join(r.issues))
    for s in status.slots:
        if rank(s.severity) >= floor:
            out[f"slot:{s.slot_name}"] = (s.severity, f"slot {s.slot_name}: " + "; ".join(s.issues))
    if status.standby is not None and rank(status.standby.severity) >= floor:
        out["standby"] = (status.standby.severity, "this standby: " + "; ".join(status.standby.issues))
    return out


def new_alerts(
    current: dict[str, tuple[str, str]], seen: dict[str, str]
) -> tuple[list[tuple[str, str, str]], dict[str, str]]:
    """Which problems to notify about now, and the updated `seen` map.

    Notify when an item first appears or escalates (warning -> critical). An item stays in `seen`
    at its worst severity while it persists, so flapping between warning and critical does not
    re-alert. Once it drops below the threshold it leaves `seen`, so a recurrence alerts again.
    """
    fresh: list[tuple[str, str, str]] = []
    nxt: dict[str, str] = {}
    for key, (sev, desc) in current.items():
        prev = seen.get(key)
        if prev is None or rank(sev) > rank(prev):
            fresh.append((key, sev, desc))
        nxt[key] = worst([sev, prev]) if prev else sev
    return fresh, nxt


def build_status(role: str, replica_rows: list[dict], slot_rows: list[dict], standby_row: dict | None) -> ReplicationStatus:
    """Rows (SQL aliases as keys) -> status with severities. Pure, so it is unit-testable."""
    replicas = []
    for r in replica_rows:
        sev, issues = assess_replica(r)
        replicas.append(ReplicaInfo(**r, severity=sev, issues=issues))
    slots = []
    for r in slot_rows:
        sev, issues = assess_slot(r)
        slots.append(SlotInfo(**r, severity=sev, issues=issues))
    standby = None
    if standby_row is not None:
        sev, issues = assess_standby(standby_row)
        standby = StandbyInfo(**standby_row, severity=sev, issues=issues)

    replicas.sort(key=lambda x: (-_ORDER[x.severity], -(x.replay_lag_bytes or 0)))
    slots.sort(key=lambda x: (-_ORDER[x.severity], -(x.retained_bytes or 0)))
    overall = worst([x.severity for x in replicas] + [x.severity for x in slots] + ([standby.severity] if standby else []))  # missing is added later by apply_expected
    return ReplicationStatus(role=role, severity=overall, replicas=replicas, slots=slots, standby=standby)  # type: ignore[arg-type]
