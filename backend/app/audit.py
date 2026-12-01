from __future__ import annotations

import hashlib
import json
import logging
import os
import sys
import threading
from datetime import datetime, timezone
from pathlib import Path

log = logging.getLogger("mobile-dba.audit")
GENESIS = "0" * 64


def _digest(body: dict) -> str:
    return hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()


class AuditLog:
    """Append-only JSONL with a hash chain: each record commits to the previous one, so editing or
    deleting a line in the middle is detectable with `python -m app.audit verify`.

    Not covered: truncating the tail, or rewriting the whole file. Ship the log to a remote
    syslog/SIEM if you need that. Run the gateway with a single worker process.
    """

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._last = GENESIS
        if path.exists():
            lines = path.read_text().splitlines()
            if lines:
                self._last = json.loads(lines[-1])["hash"]

    @staticmethod
    def default() -> "AuditLog":
        state_dir = Path(os.environ.get("MOBILE_DBA_STATE_DIR", "."))
        state_dir.mkdir(parents=True, exist_ok=True)
        return AuditLog(state_dir / "audit.jsonl")

    def record(self, *, user: str | None, action: str, outcome: str, **detail: object) -> None:
        """Never pass SQL text or secrets in `detail`."""
        body = {
            "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "user": user,
            "action": action,
            "outcome": outcome,
            **{k: v for k, v in detail.items() if v is not None},
        }
        with self._lock:
            body["prev"] = self._last
            body["hash"] = _digest(body)
            fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            try:
                os.write(fd, (json.dumps(body, sort_keys=True) + "\n").encode())
                os.fsync(fd)
            finally:
                os.close(fd)
            self._last = body["hash"]
        log.info("audit %s %s %s user=%s", action, outcome, detail.get("target", "-"), user)


def verify(path: Path) -> tuple[bool, str]:
    prev = GENESIS
    for n, line in enumerate(path.read_text().splitlines(), 1):
        try:
            rec = json.loads(line)
            claimed = rec.pop("hash")
        except (ValueError, KeyError):
            return False, f"line {n}: unreadable record"
        if rec.get("prev") != prev:
            return False, f"line {n}: chain broken (a record was removed or reordered)"
        if _digest(rec) != claimed:
            return False, f"line {n}: record was modified"
        prev = claimed
    return True, "ok"


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] != "verify":
        raise SystemExit("usage: python -m app.audit verify PATH")
    good, msg = verify(Path(sys.argv[2]))
    print(msg)
    raise SystemExit(0 if good else 1)
