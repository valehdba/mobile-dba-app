from __future__ import annotations

from abc import ABC, abstractmethod

from app.models import DBSession


class Adapter(ABC):
    """One adapter per database engine. All methods are read-only except kill()."""

    @abstractmethod
    def list_sessions(self) -> list[DBSession]:
        """Client sessions with `blocked_by` filled in (engine-specific)."""

    @abstractmethod
    def kill(self, session_id: str, mode: str) -> str:
        """Cancel the running statement or terminate the session. Returns a message."""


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
