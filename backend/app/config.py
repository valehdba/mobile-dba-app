from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

import yaml


@dataclass(frozen=True)
class Target:
    id: str
    name: str
    kind: str
    user: str
    password_env: str
    allow_kill: bool = False
    host: str | None = None
    port: int = 5432
    database: str | None = None
    dsn: str | None = None
    # Notify when a session has waited on a blocker at least this long. None = no alerts.
    alert_blocking_seconds: int | None = None
    # Notify when an unblocked session has been active / idle-in-transaction this long.
    alert_long_running_seconds: int | None = None

    @property
    def password(self) -> str:
        value = os.environ.get(self.password_env)
        if not value:
            raise RuntimeError(f"Environment variable {self.password_env} is not set")
        return value


def load_targets(path: str | None = None) -> dict[str, Target]:
    cfg_path = Path(path or os.environ.get("MOBILE_DBA_TARGETS", "targets.yaml"))
    raw = yaml.safe_load(cfg_path.read_text()) or {}
    targets: dict[str, Target] = {}
    for item in raw.get("targets", []):
        t = Target(**item)
        if t.kind not in ("postgres", "oracle"):
            raise ValueError(f"Unsupported kind for {t.id}: {t.kind}")
        targets[t.id] = t
    return targets


def api_token() -> str:
    token = os.environ.get("MOBILE_DBA_API_TOKEN", "")
    if len(token) < 24:
        raise RuntimeError("MOBILE_DBA_API_TOKEN must be set (>= 24 chars)")
    return token
