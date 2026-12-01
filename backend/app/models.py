from __future__ import annotations

from typing import Literal

from pydantic import BaseModel, Field


class TargetInfo(BaseModel):
    id: str
    name: str
    kind: Literal["postgres", "oracle"]
    allow_kill: bool
    kill_requires_proof: bool = False  # kills need a device-signed (Face ID) approval; see app/proof.py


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


class KillProof(BaseModel):
    challenge_id: str
    key_id: str
    signature: str  # base64 DER ECDSA P-256 / SHA-256 over the challenge message


class KillRequest(BaseModel):
    mode: Literal["cancel", "terminate"] = "cancel"
    confirm: bool = False
    dry_run: bool = True  # safe default: nothing happens unless the client opts out
    proof: KillProof | None = None  # required for a real kill on targets with require_kill_proof


class KillChallengeRequest(BaseModel):
    mode: Literal["cancel", "terminate"] = "cancel"


class KillChallenge(BaseModel):
    challenge_id: str
    message: str  # the exact text to sign
    expires_in: int


class EnrollRequest(BaseModel):
    code: str = Field(min_length=8, max_length=128)  # one-time code from `python -m app.users enroll-code NAME`
    public_key: str = Field(max_length=256)  # base64 of the uncompressed X9.63 P-256 point
    label: str = Field(default="", max_length=60)


class EnrollResult(BaseModel):
    key_id: str


class MeInfo(BaseModel):
    name: str
    role: str
    key_ids: list[str]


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


class WaitEventRow(BaseModel):
    wait_type: str
    wait_event: str
    avg_sessions: float  # average number of sessions in this wait per sample
    peak_sessions: int  # most sessions seen in this wait in any one sample
    percent: float  # share of all active-session samples


class WaitTypeGroup(BaseModel):
    wait_type: str
    hint: str
    avg_sessions: float
    percent: float
    events: list[WaitEventRow]


class WaitSummary(BaseModel):
    """Sampled breakdown of what active sessions are waiting on (average active sessions, ASH-style)."""

    samples: int
    interval_ms: int
    window_seconds: float  # span from first to last sample
    avg_active_sessions: float
    groups: list[WaitTypeGroup]


Severity = Literal["ok", "warning", "critical"]


class ReplicaInfo(BaseModel):
    """A standby as seen from the server it streams from (pg_stat_replication)."""

    name: str
    client: str | None = None
    state: str | None = None  # streaming, catchup, startup, backup, stopping
    sync_state: str | None = None  # async, potential, sync, quorum
    sent_lag_bytes: int | None = None
    write_lag_bytes: int | None = None
    flush_lag_bytes: int | None = None
    replay_lag_bytes: int | None = None
    write_lag_seconds: float | None = None
    flush_lag_seconds: float | None = None
    replay_lag_seconds: float | None = None
    severity: Severity = "ok"
    issues: list[str] = Field(default_factory=list)


class SlotInfo(BaseModel):
    slot_name: str
    slot_type: str
    active: bool
    retained_bytes: int | None = None  # WAL kept on disk for this slot
    wal_status: str | None = None  # reserved, extended, unreserved, lost
    safe_wal_size: int | None = None
    severity: Severity = "ok"
    issues: list[str] = Field(default_factory=list)


class StandbyInfo(BaseModel):
    """This server's own view when it is a standby."""

    receiver_status: str | None = None  # None: no WAL receiver running
    sender_host: str | None = None
    replay_lag_seconds: float | None = None  # 0 when everything received has been replayed
    last_replay_age_seconds: float | None = None  # raw age of the last replayed commit (grows on an idle primary)
    replay_backlog_bytes: int | None = None  # received but not yet replayed
    replay_paused: bool = False
    severity: Severity = "ok"
    issues: list[str] = Field(default_factory=list)


class ReplicationStatus(BaseModel):
    role: Literal["primary", "standby"]
    severity: Severity
    replicas: list[ReplicaInfo] = Field(default_factory=list)
    slots: list[SlotInfo] = Field(default_factory=list)
    standby: StandbyInfo | None = None
    missing: list[str] = Field(default_factory=list)  # expected standbys (target config) that are not connected


# gets = logical reads (both engines); cpu = CPU time (Oracle only); temp / wal = PostgreSQL only.
OrderBy = Literal["total_time", "mean_time", "calls", "rows", "reads", "gets", "cpu", "temp", "wal"]


class StatementStat(BaseModel):
    """One normalized statement from pg_stat_statements (constants appear as $1, $2 ...)."""

    queryid: str | None = None  # NULL for other users' statements when the role lacks pg_read_all_stats
    user: str | None = None
    database: str | None = None
    query: str
    calls: int
    total_ms: float
    mean_ms: float
    max_ms: float | None = None  # not tracked by Oracle's v$sqlstats
    stddev_ms: float | None = None  # not tracked by Oracle's v$sqlstats
    cpu_ms: float | None = None  # Oracle only
    rows: int
    rows_per_call: float
    pct_of_total_time: float  # share of all execution time recorded in the view
    cache_hit_pct: float | None = None  # shared buffers hit / (hit + read); None when no block access
    shared_read_bytes: int | None = None  # read from outside the buffer cache (disk or OS cache)
    logical_reads: int | None = None  # buffer accesses: PostgreSQL hit + read blocks, Oracle buffer gets
    temp_bytes: int | None = None  # PostgreSQL: temp-file reads + writes (sorts / hashes that spilled)
    wal_bytes: int | None = None  # PostgreSQL only


class TopSql(BaseModel):
    source: str = "pg_stat_statements"  # or "v$sqlstats"
    available: bool
    reason: str | None = None  # why it is unavailable, with the fix
    order_by: OrderBy = "total_time"
    stats_since_seconds: float | None = None  # how long the statistics have been collecting
    evicted: int | None = None  # entries deallocated because pg_stat_statements.max is too low
    limited_visibility: bool = False  # the role cannot see other users' query text
    statements: list[StatementStat] = Field(default_factory=list)
