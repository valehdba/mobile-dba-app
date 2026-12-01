from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable
from dataclasses import dataclass, field

from app.apns import ApnsClient
from app.config import Target
from app.db.base import Adapter, filter_long_running
from app.db.replication import alert_items, apply_expected, confirm_missing, new_alerts, rank, worst
from app.devices import DeviceStore
from app.fmt import fmt_duration
from app.models import DBSession, ReplicationStatus
from app.users import UserDirectory

log = logging.getLogger("mobile-dba.alerts")


@dataclass(frozen=True)
class BlockGroup:
    root: DBSession
    victims: list[DBSession]

    @property
    def max_wait(self) -> float:
        return max((v.duration_seconds or 0) for v in self.victims)


def root_blocker(s: DBSession, by_id: dict[str, DBSession]) -> DBSession:
    """Follow blocked_by to the head of the chain. Cycle-safe; unknown blockers get a stub."""
    seen = {s.id}
    cur = s
    while cur.blocked_by:
        nxt_id = cur.blocked_by[0]
        nxt = by_id.get(nxt_id)
        if nxt is None:
            return DBSession(id=nxt_id)  # blocker not visible to us (e.g. background process)
        if nxt.id in seen:
            break
        seen.add(nxt.id)
        cur = nxt
    return cur


def find_block_groups(sessions: list[DBSession], min_wait: float) -> list[BlockGroup]:
    """Group sessions waiting >= min_wait seconds by the root blocker of their chain."""
    by_id = {s.id: s for s in sessions}
    groups: dict[str, list[DBSession]] = {}
    roots: dict[str, DBSession] = {}
    for s in sessions:
        if not s.blocked_by or (s.duration_seconds or 0) < min_wait:
            continue
        root = root_blocker(s, by_id)
        roots[root.id] = root
        groups.setdefault(root.id, []).append(s)
    return [BlockGroup(roots[rid], victims) for rid, victims in groups.items()]


def alert_text(target: Target, g: BlockGroup) -> tuple[str, str]:
    """Push text. Deliberately excludes SQL text: payloads transit Apple's servers."""
    n = len(g.victims)
    who = f" ({g.root.user})" if g.root.user else ""
    title = f"Blocking on {target.name}"
    body = (
        f"Session #{g.root.id}{who} blocks {n} session{'s' if n != 1 else ''}, "
        f"longest wait {fmt_duration(g.max_wait)}"
    )
    return title, body


def find_long_running(sessions: list[DBSession], min_seconds: float) -> list[DBSession]:
    """Active / idle-in-transaction sessions over the threshold, longest first.

    Blocked sessions are skipped: the blocking alert already covers them, and
    their duration is mostly lock wait rather than work.
    """
    return [s for s in filter_long_running(sessions, min_seconds) if not s.blocked_by]


def long_running_text(target: Target, sessions: list[DBSession], threshold: float) -> tuple[str, str]:
    """Push text for newly long-running sessions. No SQL text (payloads transit Apple)."""
    longest = max(sessions, key=lambda s: s.duration_seconds or 0)
    who = f" ({longest.user})" if longest.user else ""
    dur = fmt_duration(longest.duration_seconds or 0)
    title = f"Long-running on {target.name}"
    if len(sessions) == 1:
        verb = "idle in transaction" if (longest.state or "").lower() == "idle in transaction" else "running"
        return title, f"Session #{longest.id}{who} {verb} for {dur}"
    return title, f"{len(sessions)} sessions over {fmt_duration(threshold)}; longest #{longest.id}{who} at {dur}"


def replication_text(target: Target, fresh: list[tuple[str, str, str]]) -> tuple[str, str]:
    """Push text for new replication problems. Names infrastructure (standbys, slots), never SQL."""
    ordered = sorted(fresh, key=lambda f: (-rank(f[1]), f[0]))
    title = f"Replication {worst([sev for _, sev, _ in ordered])} on {target.name}"
    descs = [d for _, _, d in ordered]
    body = descs[0] if len(descs) == 1 else f"{len(descs)} problems: " + " | ".join(descs)
    return title, body if len(body) <= 200 else body[:199] + "\u2026"


@dataclass
class PollState:
    """What has already been notified, per target. Entries drop out when resolved, so a recurrence alerts again."""

    blocking: dict[str, set[str]] = field(default_factory=dict)  # root blocker ids
    long: dict[str, set[str]] = field(default_factory=dict)  # session ids
    replication: dict[str, dict[str, str]] = field(default_factory=dict)  # item key -> worst severity notified
    missing_streak: dict[str, dict[str, int]] = field(default_factory=dict)  # target -> expected standby -> polls missing


async def _poll_sessions(t: Target, adapter: Adapter, st: PollState, apns: ApnsClient, devices: DeviceStore,
                         directory: UserDirectory) -> None:
    try:
        sessions = await asyncio.to_thread(adapter.list_sessions)
    except Exception as exc:
        log.warning("poll failed on %s: %s", t.id, type(exc).__name__)
        return

    if t.alert_blocking_seconds is not None:
        groups = find_block_groups(sessions, t.alert_blocking_seconds)
        fresh = {g.root.id for g in groups} - st.blocking.get(t.id, set())
        st.blocking[t.id] = {g.root.id for g in groups}
        for g in groups:
            if g.root.id in fresh:
                log.info("blocking alert target=%s root=%s victims=%d", t.id, g.root.id, len(g.victims))
                await push_all(apns, devices, directory, t.id, *alert_text(t, g))

    if t.alert_long_running_seconds is not None:
        long_rows = find_long_running(sessions, t.alert_long_running_seconds)
        new = [s for s in long_rows if s.id not in st.long.get(t.id, set())]
        st.long[t.id] = {s.id for s in long_rows}
        if new:  # one push per target per poll, however many crossed the line
            log.info("long-running alert target=%s sessions=%d", t.id, len(new))
            await push_all(apns, devices, directory, t.id, *long_running_text(t, new, t.alert_long_running_seconds))


async def _poll_replication(t: Target, adapter: Adapter, st: PollState, apns: ApnsClient, devices: DeviceStore,
                            directory: UserDirectory) -> None:
    try:
        status: ReplicationStatus = await asyncio.to_thread(adapter.replication_status)
    except Exception as exc:
        log.warning("replication poll failed on %s: %s", t.id, type(exc).__name__)
        return  # keep `seen`: a failed poll is not a recovery
    status = apply_expected(status, t.expected_standbys)
    confirmed = confirm_missing(st.missing_streak.setdefault(t.id, {}), status.missing, t.standby_missing_polls)
    fresh, st.replication[t.id] = new_alerts(alert_items(status, t.alert_replication or "critical", confirmed),
                                             st.replication.get(t.id, {}))
    if fresh:  # one push per target per poll for everything new
        log.info("replication alert target=%s items=%d", t.id, len(fresh))
        await push_all(apns, devices, directory, t.id, *replication_text(t, fresh))


async def run_poller(
    targets: list[Target],
    adapter_for: Callable[[Target], Adapter],
    apns: ApnsClient,
    devices: DeviceStore,
    directory: UserDirectory,
    interval: float,
) -> None:
    st = PollState()
    while True:
        for t in targets:
            adapter = adapter_for(t)
            if t.alert_blocking_seconds is not None or t.alert_long_running_seconds is not None:
                await _poll_sessions(t, adapter, st, apns, devices, directory)
            if t.alert_replication is not None or t.expected_standbys:
                await _poll_replication(t, adapter, st, apns, devices, directory)
        await asyncio.sleep(interval)


async def push_all(
    apns: ApnsClient, devices: DeviceStore, directory: UserDirectory, target_id: str, title: str, body: str
) -> None:
    """Send only to devices whose owner is still a user and may see this target."""
    for token, sandbox, user in devices.all():
        if not directory.can_access(user, target_id):
            continue
        try:
            ok = await apns.send(token, sandbox, title, body, thread_id=target_id)
        except Exception as exc:
            log.warning("apns send failed: %s", type(exc).__name__)
            continue
        if not ok:
            devices.remove(token)
