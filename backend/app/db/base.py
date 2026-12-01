from __future__ import annotations

from abc import ABC, abstractmethod

from app.models import DBSession, LockNode, ReplicationStatus, TopSql


class UnsupportedOrder(ValueError):
    """A valid top-SQL ordering that this database engine cannot provide (e.g. WAL on Oracle)."""


class Adapter(ABC):
    """One adapter per database engine. All methods are read-only except kill()."""

    @abstractmethod
    def list_sessions(self) -> list[DBSession]:
        """Client sessions with `blocked_by` filled in (engine-specific)."""

    @abstractmethod
    def kill(self, session_id: str, mode: str) -> str:
        """Cancel the running statement or terminate the session. Returns a message."""

    def wait_samples(self, samples: int, interval_ms: int) -> list[list[tuple[str, str, int]]]:
        """Repeated snapshots of (wait_type, wait_event, sessions) for active sessions."""
        raise NotImplementedError

    def replication_status(self) -> ReplicationStatus:
        """Replicas, slots and lag for this server."""
        raise NotImplementedError

    def top_sql(self, order_by: str, limit: int, min_calls: int, include_monitoring: bool,
                database: str | None) -> TopSql:
        """The most expensive statements (PostgreSQL: pg_stat_statements)."""
        raise NotImplementedError


def link_blockers(sessions: list[DBSession]) -> list[DBSession]:
    """Fill `blocking` from the `blocked_by` edges."""
    by_id = {s.id: s for s in sessions}
    for s in sessions:
        s.blocking = []
    for s in sessions:
        for blocker_id in s.blocked_by:
            blocker = by_id.get(blocker_id)
            if blocker is not None and s.id not in blocker.blocking:
                blocker.blocking.append(s.id)
    return sessions


def filter_long_running(sessions: list[DBSession], min_seconds: float) -> list[DBSession]:
    rows = [
        s
        for s in sessions
        if (s.state or "").lower() in ("active", "idle in transaction")
        and (s.duration_seconds or 0) >= min_seconds
    ]
    return sorted(rows, key=lambda s: s.duration_seconds or 0, reverse=True)


def filter_blocking(sessions: list[DBSession]) -> list[DBSession]:
    """Sessions that are blocked or blocking, blockers first."""
    rows = [s for s in link_blockers(sessions) if s.blocked_by or s.blocking]
    return sorted(rows, key=lambda s: (not s.blocking, -(s.duration_seconds or 0)))


def build_lock_tree(sessions: list[DBSession]) -> list[LockNode]:
    """Blocking forest: roots are sessions that block others but are not blocked themselves.

    A session with several blockers is placed under its first one (it still lists all in
    `blocked_by`). A blocker we cannot see (e.g. a background process) becomes a stub root.
    Blocking cycles have no natural root, so the longest-waiting member is promoted and flagged.
    """
    by_id = {s.id: s for s in sessions}
    children: dict[str, list[str]] = {}
    for s in sessions:
        if s.blocked_by:
            children.setdefault(s.blocked_by[0], []).append(s.id)
    for parent in children:
        if parent not in by_id:
            by_id[parent] = DBSession(id=parent, state="not visible")

    seen: set[str] = set()

    def make(sid: str) -> LockNode:
        seen.add(sid)
        kids = [make(c) for c in children.get(sid, []) if c not in seen]
        kids.sort(key=lambda n: (-n.descendants, -(n.session.duration_seconds or 0)))
        return LockNode(
            session=by_id[sid],
            children=kids,
            descendants=sum(1 + k.descendants for k in kids),
            max_wait_seconds=max(
                (max(k.session.duration_seconds or 0, k.max_wait_seconds) for k in kids), default=0
            ),
        )

    roots = [make(sid) for sid in children if not by_id[sid].blocked_by]
    while True:  # anything still unvisited is on a cycle
        left = [sid for sid in children if sid not in seen]
        if not left:
            break
        head = max(left, key=lambda sid: by_id[sid].duration_seconds or 0)
        node = make(head)
        node.cycle = True
        roots.append(node)
    roots.sort(key=lambda n: (-n.descendants, -n.max_wait_seconds))
    return roots
