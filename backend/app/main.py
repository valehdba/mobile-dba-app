from __future__ import annotations

import hmac
import logging
import re
from functools import lru_cache

from fastapi import Depends, FastAPI, Header, HTTPException, Query

from app.config import Target, api_token, load_targets
from app.db.base import Adapter, filter_blocking, filter_long_running
from app.db.oracle import OracleAdapter
from app.db.postgres import PostgresAdapter
from app.models import DBSession, KillRequest, KillResult, TargetInfo

log = logging.getLogger("mobile-dba")
app = FastAPI(title="mobile-dba gateway", version="0.1.0")

_ID_RE = re.compile(r"^\d+(,\d+)?$")


@lru_cache
def targets() -> dict[str, Target]:
    return load_targets()


def require_token(authorization: str = Header(default="")) -> None:
    supplied = authorization.removeprefix("Bearer ").strip()
    if not hmac.compare_digest(supplied, api_token()):
        raise HTTPException(status_code=401, detail="invalid token")


def get_target(target_id: str) -> Target:
    t = targets().get(target_id)
    if t is None:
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


@app.get("/api/targets", response_model=list[TargetInfo], dependencies=[Depends(require_token)])
def list_targets() -> list[TargetInfo]:
    return [
        TargetInfo(id=t.id, name=t.name, kind=t.kind, allow_kill=t.allow_kill)  # type: ignore[arg-type]
        for t in targets().values()
    ]


@app.get(
    "/api/targets/{target_id}/sessions",
    response_model=list[DBSession],
    dependencies=[Depends(require_token)],
)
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


@app.get(
    "/api/targets/{target_id}/long-running",
    response_model=list[DBSession],
    dependencies=[Depends(require_token)],
)
def long_running(
    t: Target = Depends(get_target), min_seconds: float = Query(default=60, ge=0)
) -> list[DBSession]:
    return filter_long_running(fetch_sessions(t), min_seconds)


@app.get(
    "/api/targets/{target_id}/blocking",
    response_model=list[DBSession],
    dependencies=[Depends(require_token)],
)
def blocking(t: Target = Depends(get_target)) -> list[DBSession]:
    return filter_blocking(fetch_sessions(t))


@app.post(
    "/api/targets/{target_id}/sessions/{session_id}/kill",
    response_model=KillResult,
    dependencies=[Depends(require_token)],
)
def kill_session(session_id: str, body: KillRequest, t: Target = Depends(get_target)) -> KillResult:
    if not _ID_RE.match(session_id):
        raise HTTPException(status_code=422, detail="bad session id")
    if not t.allow_kill:
        raise HTTPException(status_code=403, detail="kill is disabled for this target")

    session = next((s for s in fetch_sessions(t) if s.id == session_id), None)
    if session is None:
        raise HTTPException(status_code=404, detail="session not found (already gone?)")

    if body.dry_run or not body.confirm:
        return KillResult(
            dry_run=True,
            executed=False,
            mode=body.mode,
            session=session,
            message="dry run: nothing was changed",
        )

    log.warning("KILL target=%s session=%s mode=%s", t.id, session_id, body.mode)
    try:
        msg = adapter_for(t).kill(session_id, body.mode)
    except Exception as exc:
        log.exception("kill failed on %s", t.id)
        raise HTTPException(status_code=502, detail=f"kill failed: {type(exc).__name__}")
    return KillResult(dry_run=False, executed=True, mode=body.mode, session=session, message=msg)
