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
    # PostgreSQL only: notify when a standby or replication slot reaches this severity ("warning" or "critical").
    alert_replication: str | None = None
    # PostgreSQL only: standbys that must be connected, by application_name or client address. A listed standby that is not
    # in pg_stat_replication is shown as missing, and alerted after `standby_missing_polls` consecutive polls.
    expected_standbys: list[str] | None = None
    standby_missing_polls: int = 2
    # A real cancel/terminate needs a signature from an enrolled phone (Secure Enclave key, Face ID): see app/proof.py.
    require_kill_proof: bool = False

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
        if t.alert_replication is not None:
            if t.alert_replication not in ("warning", "critical"):
                raise ValueError(f"{t.id}: alert_replication must be 'warning' or 'critical'")
            if t.kind != "postgres":
                raise ValueError(f"{t.id}: alert_replication is only supported for postgres targets")
        if t.expected_standbys is not None:
            if t.kind != "postgres":
                raise ValueError(f"{t.id}: expected_standbys is only supported for postgres targets")
            if not isinstance(t.expected_standbys, list) or not all(isinstance(x, str) and x.strip() for x in t.expected_standbys):
                raise ValueError(f"{t.id}: expected_standbys must be a list of non-empty names")
        if not isinstance(t.require_kill_proof, bool):
            raise ValueError(f"{t.id}: require_kill_proof must be true or false")
        if not isinstance(t.standby_missing_polls, int) or t.standby_missing_polls < 1:
            raise ValueError(f"{t.id}: standby_missing_polls must be an integer >= 1")
        targets[t.id] = t
    return targets
