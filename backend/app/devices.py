from __future__ import annotations

import json
import os
import re
import threading
from pathlib import Path

TOKEN_RE = re.compile(r"^[0-9a-fA-F]{32,200}$")


class DeviceStore:
    """Registered APNs device tokens and their owner: {token: {"sandbox": bool, "user": str}}."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._data: dict[str, dict] = {}
        if path.exists():
            # Entries without an owner (pre-users format) are dropped; the app re-registers on launch.
            self._data = {t: v for t, v in json.loads(path.read_text()).items() if "user" in v}

    @staticmethod
    def default() -> "DeviceStore":
        state_dir = Path(os.environ.get("MOBILE_DBA_STATE_DIR", "."))
        state_dir.mkdir(parents=True, exist_ok=True)
        return DeviceStore(state_dir / "devices.json")

    def _save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self._data))
        os.chmod(tmp, 0o600)
        tmp.replace(self.path)

    def add(self, token: str, sandbox: bool, user: str) -> None:
        """Re-registering a token under another user (phone handed over) moves it to that user."""
        with self._lock:
            self._data[token.lower()] = {"sandbox": sandbox, "user": user}
            self._save()

    def remove(self, token: str, owner: str | None = None) -> bool:
        """With `owner`, only that user's registration is removed. Returns whether anything was removed."""
        with self._lock:
            entry = self._data.get(token.lower())
            if entry is None or (owner is not None and entry["user"] != owner):
                return False
            del self._data[token.lower()]
            self._save()
            return True

    def all(self) -> list[tuple[str, bool, str]]:
        with self._lock:
            return [(t, v["sandbox"], v["user"]) for t, v in self._data.items()]
