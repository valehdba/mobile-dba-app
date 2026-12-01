from __future__ import annotations

from typing import Literal

from pydantic import BaseModel, Field


class TargetInfo(BaseModel):
    id: str
    name: str
    kind: Literal["postgres", "oracle"]
    allow_kill: bool


class DBSession(BaseModel):
    """Vendor-neutral session. Oracle ids look like "sid,serial#"."""

    id: str
    user: str | None = None
    database: str | None = None
    application: str | None = None
    client: str | None = None
    state: str | None = None
    wait_event: str | None = None
    duration_seconds: float | None = None
    query: str | None = None
    blocked_by: list[str] = Field(default_factory=list)
    blocking: list[str] = Field(default_factory=list)


class DeviceRegistration(BaseModel):
    token: str
    sandbox: bool = False  # True for debug builds (APNs sandbox host)


class KillRequest(BaseModel):
    mode: Literal["cancel", "terminate"] = "cancel"
    confirm: bool = False
    dry_run: bool = True  # safe default: nothing happens unless the client opts out


class KillResult(BaseModel):
    dry_run: bool
    executed: bool
    mode: str
    session: DBSession | None = None
    message: str


class LockNode(BaseModel):
    """One session in a blocking tree. Children are the sessions it directly blocks."""

    session: DBSession
    children: list[LockNode] = Field(default_factory=list)
    descendants: int = 0  # total sessions waiting below this one, at any depth
    max_wait_seconds: float = 0  # longest wait among those descendants
    cycle: bool = False  # root chosen from a blocking cycle (deadlock), not a true head of chain


LockNode.model_rebuild()
