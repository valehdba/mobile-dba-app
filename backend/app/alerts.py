from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable
from dataclasses import dataclass

from app.apns import ApnsClient
from app.config import Target
from app.db.base import Adapter
from app.devices import DeviceStore
from app.models import DBSession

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


def fmt_duration(seconds: float) -> str:
    t = int(seconds)
    if t >= 3600:
        return f"{t // 3600}h {t % 3600 // 60}m"
    if t >= 60:
        return f"{t // 60}m {t % 60}s"
    return f"{t}s"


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


async def run_poller(
    targets: list[Target],
    adapter_for: Callable[[Target], Adapter],
    apns: ApnsClient,
    devices: DeviceStore,
    interval: float,
) -> None:
    alerted: dict[str, set[str]] = {}  # target id -> root blocker ids already notified
    while True:
        for t in targets:
            if t.alert_blocking_seconds is None:
                continue
            try:
                sessions = await asyncio.to_thread(adapter_for(t).list_sessions)
            except Exception as exc:
                log.warning("poll failed on %s: %s", t.id, type(exc).__name__)
                continue
            groups = find_block_groups(sessions, t.alert_blocking_seconds)
            current = {g.root.id for g in groups}
            fresh = current - alerted.get(t.id, set())
            alerted[t.id] = current  # resolved chains drop out, so a recurrence alerts again
            for g in groups:
                if g.root.id in fresh:
                    await notify_all(apns, devices, t, g)
        await asyncio.sleep(interval)


async def notify_all(apns: ApnsClient, devices: DeviceStore, t: Target, g: BlockGroup) -> None:
    title, body = alert_text(t, g)
    log.info("alert target=%s root=%s victims=%d", t.id, g.root.id, len(g.victims))
    for token, sandbox in devices.all():
        try:
            ok = await apns.send(token, sandbox, title, body, thread_id=t.id)
        except Exception as exc:
            log.warning("apns send failed: %s", type(exc).__name__)
            continue
        if not ok:
            devices.remove(token)
