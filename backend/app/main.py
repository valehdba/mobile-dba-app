from __future__ import annotations

import asyncio
import logging
import os
import re
from contextlib import asynccontextmanager
from functools import lru_cache

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request

from app.alerts import run_poller
from app.apns import ApnsClient, ApnsConfig
from app.audit import AuditLog
from app.config import Target, load_targets
from app.db.base import Adapter, UnsupportedOrder, build_lock_tree, filter_blocking, filter_long_running
from app.db.oracle import OracleAdapter
from app.db.postgres import PostgresAdapter
from app.db.replication import apply_expected
from app.db.waits import summarize
from app.devices import TOKEN_RE, DeviceStore
from app.models import (DBSession, DeviceRegistration, EnrollRequest, EnrollResult, KillChallenge, KillChallengeRequest,
                        KillRequest, KillResult, LockNode, MeInfo, OrderBy, ReplicationStatus, TargetInfo, TopSql, WaitSummary)
from app.proof import CHALLENGE_TTL, ChallengeStore, EnrollCodes, KeyStore, check_proof, parse_public_key
from app.users import User, UserDirectory

log = logging.getLogger("mobile-dba")

_ID_RE = re.compile(r"^\d+(,\d+)?$")


@lru_cache
def targets() -> dict[str, Target]:
    return load_targets()


@lru_cache
def devices() -> DeviceStore:
    return DeviceStore.default()


@lru_cache
def directory() -> UserDirectory:
    return UserDirectory()


@lru_cache
def audit_log() -> AuditLog:
    return AuditLog.default()


@lru_cache
def keys() -> KeyStore:
    return KeyStore.default()


@lru_cache
def enroll_codes() -> EnrollCodes:
    return EnrollCodes.default()


@lru_cache
def challenges() -> ChallengeStore:
    return ChallengeStore()


@asynccontextmanager
async def lifespan(_: FastAPI):
    directory()  # fail fast if there are no users or the file is broken
    audit_log()
    task: asyncio.Task | None = None
    apns: ApnsClient | None = None
    watched = [
        t
        for t in targets().values()
        if t.alert_blocking_seconds is not None
        or t.alert_long_running_seconds is not None
        or t.alert_replication is not None
        or bool(t.expected_standbys)
    ]
    cfg = ApnsConfig.from_env()
    if watched and cfg is None:
        log.warning("alert thresholds set but APNS_* env vars missing: alerts disabled")
    elif watched and cfg is not None:
        apns = ApnsClient(cfg)
        interval = float(os.environ.get("MOBILE_DBA_POLL_SECONDS", "30"))
        task = asyncio.create_task(run_poller(watched, adapter_for, apns, devices(), directory(), interval))
        log.info("alerts on for %d target(s), every %ss", len(watched), interval)
    yield
    if task:
        task.cancel()
    if apns:
        await apns.aclose()


app = FastAPI(title="mobile-dba gateway", version="0.3.0", lifespan=lifespan)


def client_ip(request: Request) -> str | None:
    # Behind a reverse proxy this is the proxy's address; X-Forwarded-For is deliberately not trusted.
    return request.client.host if request.client else None


def current_user(request: Request, authorization: str = Header(default="")) -> User:
    token = authorization.removeprefix("Bearer ").strip()
    user = directory().authenticate(token) if token else None
    if user is None:
        audit_log().record(user=None, action="auth", outcome="failed", ip=client_ip(request))
        raise HTTPException(status_code=401, detail="invalid token")
    return user


def get_target(target_id: str, me: User = Depends(current_user)) -> Target:
    t = targets().get(target_id)
    if t is None or not me.can_access(t.id):  # same answer for "missing" and "not yours"
        raise HTTPException(status_code=404, detail="unknown target")
    return t


def adapter_for(t: Target) -> Adapter:
    return PostgresAdapter(t) if t.kind == "postgres" else OracleAdapter(t)


def fetch_sessions(t: Target) -> list[DBSession]:
    try:
        return adapter_for(t).list_sessions()
    except HTTPException:
        raise
    except Exception as exc:  # driver errors: report, never leak credentials
        log.exception("query failed on %s", t.id)
        raise HTTPException(status_code=502, detail=f"database error: {type(exc).__name__}")


@app.get("/healthz")
def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.put("/api/devices", status_code=204)
def register_device(body: DeviceRegistration, request: Request, me: User = Depends(current_user)) -> None:
    if not TOKEN_RE.match(body.token):
        raise HTTPException(status_code=422, detail="bad device token")
    devices().add(body.token, body.sandbox, me.name)
    audit_log().record(
        user=me.name, action="device_register", outcome="ok", ip=client_ip(request), device=body.token[:8]
    )


@app.delete("/api/devices/{token}", status_code=204)
def unregister_device(token: str, request: Request, me: User = Depends(current_user)) -> None:
    removed = devices().remove(token, owner=me.name)  # you can only remove your own devices
    audit_log().record(
        user=me.name,
        action="device_unregister",
        outcome="ok" if removed else "not_found",
        ip=client_ip(request),
        device=token[:8],
    )


@app.get("/api/me", response_model=MeInfo)
def whoami(me: User = Depends(current_user)) -> MeInfo:
    return MeInfo(name=me.name, role=me.role, key_ids=[k.key_id for k in keys().for_user(me.name)])


@app.post("/api/me/keys", response_model=EnrollResult)
def enroll_key(body: EnrollRequest, request: Request, me: User = Depends(current_user)) -> EnrollResult:
    """Enroll this phone's Secure Enclave public key. Needs the one-time code an admin issued for this user, so a leaked
    bearer token alone cannot enroll an attacker's key."""
    ip = client_ip(request)
    codes = enroll_codes()
    if codes.locked(me.name):
        audit_log().record(user=me.name, action="key_enroll", outcome="locked", ip=ip)
        raise HTTPException(status_code=429, detail="too many wrong enrollment codes; try again later")
    try:
        parse_public_key(body.public_key)  # malformed keys are rejected without burning the code
    except ValueError as exc:
        audit_log().record(user=me.name, action="key_enroll", outcome="rejected", ip=ip, reason="bad public key")
        raise HTTPException(status_code=422, detail=str(exc))
    if not codes.consume(me.name, body.code):
        codes.record_failure(me.name)
        audit_log().record(user=me.name, action="key_enroll", outcome="denied", ip=ip, reason="bad or expired code")
        raise HTTPException(status_code=403, detail="invalid or expired enrollment code")
    key_id = keys().add(me.name, body.public_key, body.label.strip())
    audit_log().record(user=me.name, action="key_enroll", outcome="ok", ip=ip, key=key_id, label=body.label.strip() or None)
    return EnrollResult(key_id=key_id)


@app.get("/api/targets", response_model=list[TargetInfo])
def list_targets(me: User = Depends(current_user)) -> list[TargetInfo]:
    return [
        # allow_kill is what *this user* may do, so the app hides kill for viewers
        TargetInfo(id=t.id, name=t.name, kind=t.kind, allow_kill=t.allow_kill and me.can_kill,  # type: ignore[arg-type]
                   kill_requires_proof=t.require_kill_proof and t.allow_kill and me.can_kill)
        for t in targets().values()
        if me.can_access(t.id)
    ]


@app.get("/api/targets/{target_id}/sessions", response_model=list[DBSession])
def sessions(
    t: Target = Depends(get_target),
    state: str | None = None,
    user: str | None = None,
    min_seconds: float = Query(default=0, ge=0),
) -> list[DBSession]:
    rows = fetch_sessions(t)
    if state:
        rows = [s for s in rows if (s.state or "").lower() == state.lower()]
    if user:
        rows = [s for s in rows if (s.user or "").lower() == user.lower()]
    rows = [s for s in rows if (s.duration_seconds or 0) >= min_seconds]
    return sorted(rows, key=lambda s: s.duration_seconds or 0, reverse=True)


@app.get("/api/targets/{target_id}/long-running", response_model=list[DBSession])
def long_running(
    t: Target = Depends(get_target), min_seconds: float = Query(default=60, ge=0)
) -> list[DBSession]:
    return filter_long_running(fetch_sessions(t), min_seconds)


@app.get("/api/targets/{target_id}/blocking", response_model=list[DBSession])
def blocking(t: Target = Depends(get_target)) -> list[DBSession]:
    return filter_blocking(fetch_sessions(t))


@app.get("/api/targets/{target_id}/lock-tree", response_model=list[LockNode])
def lock_tree(t: Target = Depends(get_target)) -> list[LockNode]:
    return build_lock_tree(fetch_sessions(t))


@app.get("/api/targets/{target_id}/wait-events", response_model=WaitSummary)
def wait_events(
    t: Target = Depends(get_target),
    samples: int = Query(default=5, ge=1, le=50),
    interval_ms: int = Query(default=200, ge=50, le=1000),
) -> WaitSummary:
    """Average active sessions by wait type/event, from repeated pg_stat_activity snapshots (PostgreSQL)."""
    if samples * interval_ms > 5000:
        raise HTTPException(status_code=422, detail="samples * interval_ms must be at most 5000")
    try:
        raw = adapter_for(t).wait_samples(samples, interval_ms)
    except NotImplementedError:
        raise HTTPException(status_code=501, detail=f"wait-event summary is not available for {t.kind} yet")
    except Exception as exc:
        log.exception("wait sampling failed on %s", t.id)
        raise HTTPException(status_code=502, detail=f"database error: {type(exc).__name__}")
    return summarize(raw, interval_ms)


@app.get("/api/targets/{target_id}/replication", response_model=ReplicationStatus)
def replication(t: Target = Depends(get_target)) -> ReplicationStatus:
    """Standbys, replication slots and lag. Works on a primary or a standby (PostgreSQL)."""
    try:
        return apply_expected(adapter_for(t).replication_status(), t.expected_standbys)  # shown at once, no grace period
    except NotImplementedError:
        raise HTTPException(status_code=501, detail=f"replication status is not available for {t.kind} yet")
    except Exception as exc:
        log.exception("replication query failed on %s", t.id)
        raise HTTPException(status_code=502, detail=f"database error: {type(exc).__name__}")


@app.get("/api/targets/{target_id}/top-sql", response_model=TopSql)
def top_sql(
    t: Target = Depends(get_target),
    order_by: OrderBy = "total_time",
    limit: int = Query(default=20, ge=1, le=100),
    min_calls: int = Query(default=1, ge=1),
    include_monitoring: bool = False,
    database: str | None = Query(default=None, max_length=63),
) -> TopSql:
    """Most expensive statements: pg_stat_statements (PostgreSQL) or v$sqlstats (Oracle). `database` is PostgreSQL only."""
    try:
        return adapter_for(t).top_sql(order_by, limit, min_calls, include_monitoring, database)
    except UnsupportedOrder as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    except NotImplementedError:
        raise HTTPException(status_code=501, detail=f"top SQL is not available for {t.kind} yet")
    except Exception as exc:
        log.exception("top-sql query failed on %s", t.id)
        raise HTTPException(status_code=502, detail=f"database error: {type(exc).__name__}")


@app.post("/api/targets/{target_id}/sessions/{session_id}/kill-challenge", response_model=KillChallenge)
def kill_challenge(
    session_id: str,
    body: KillChallengeRequest,
    request: Request,
    t: Target = Depends(get_target),
    me: User = Depends(current_user),
) -> KillChallenge:
    """A single-use challenge (60 s) for the phone to sign. It is bound to this user, target, session and mode."""
    def deny(status: int, detail: str, reason: str) -> HTTPException:
        audit_log().record(user=me.name, action="kill_challenge", outcome="denied", ip=client_ip(request), target=t.id,
                           session=session_id, mode=body.mode, reason=reason)
        return HTTPException(status_code=status, detail=detail)

    if not _ID_RE.match(session_id):
        raise deny(422, "bad session id", "bad session id")
    if not me.can_kill:
        raise deny(403, "your account cannot cancel or terminate sessions", "role")
    if not t.allow_kill:
        raise deny(403, "kill is disabled for this target", "kill disabled on target")
    ch = challenges().issue(me.name, t.id, session_id, body.mode)
    audit_log().record(user=me.name, action="kill_challenge", outcome="issued", ip=client_ip(request), target=t.id,
                       session=session_id, mode=body.mode)
    return KillChallenge(challenge_id=ch.id, message=ch.message, expires_in=CHALLENGE_TTL)


@app.post("/api/targets/{target_id}/sessions/{session_id}/kill", response_model=KillResult)
def kill_session(
    session_id: str,
    body: KillRequest,
    request: Request,
    t: Target = Depends(get_target),
    me: User = Depends(current_user),
) -> KillResult:
    dry_run = body.dry_run or not body.confirm

    def rec(outcome: str, **detail: object) -> None:
        audit_log().record(
            user=me.name,
            action="kill",
            outcome=outcome,
            ip=client_ip(request),
            target=t.id,
            session=session_id,
            mode=body.mode,
            dry_run=dry_run,
            **detail,
        )

    if not _ID_RE.match(session_id):
        rec("rejected", reason="bad session id")
        raise HTTPException(status_code=422, detail="bad session id")
    if not me.can_kill:
        rec("denied", reason="role")
        raise HTTPException(status_code=403, detail="your account cannot cancel or terminate sessions")
    if not t.allow_kill:
        rec("denied", reason="kill disabled on target")
        raise HTTPException(status_code=403, detail="kill is disabled for this target")

    session = next((s for s in fetch_sessions(t) if s.id == session_id), None)
    if session is None:
        rec("not_found")
        raise HTTPException(status_code=404, detail="session not found (already gone?)")
    who = {"session_user": session.user, "database": session.database}  # no SQL text in the audit log

    if dry_run:
        rec("dry_run", **who)
        return KillResult(
            dry_run=True,
            executed=False,
            mode=body.mode,
            session=session,
            message="dry run: nothing was changed",
        )

    proof_info: dict[str, object] = {}
    if t.require_kill_proof:  # a leaked token is not enough: the enrolled phone must have signed this exact kill
        if body.proof is None:
            rec("denied", reason="proof_missing", **who)
            raise HTTPException(status_code=403, detail="this target requires a device-signed approval (Face ID)")
        ok, why = check_proof(body.proof.challenge_id, body.proof.key_id, body.proof.signature, user=me.name, target=t.id,
                              session=session_id, mode=body.mode, keys=keys(), challenges=challenges())
        if not ok:
            rec("denied", reason=f"proof_{why}", key=body.proof.key_id, **who)
            raise HTTPException(status_code=403, detail=f"the device approval was rejected ({why})")
        proof_info = {"proof": "verified", "key": body.proof.key_id}

    rec("attempt", **who, **proof_info)  # written before acting, so a crash mid-kill still leaves a trace
    try:
        msg = adapter_for(t).kill(session_id, body.mode)
    except Exception as exc:
        log.exception("kill failed on %s", t.id)
        rec("failed", error=type(exc).__name__, **who, **proof_info)
        raise HTTPException(status_code=502, detail=f"kill failed: {type(exc).__name__}")
    rec("executed", result=msg, **who, **proof_info)
    return KillResult(dry_run=False, executed=True, mode=body.mode, session=session, message=msg)
