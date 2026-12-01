from __future__ import annotations

import json
import os
import re
import threading
from pathlib import Path

TOKEN_RE = re.compile(r"^[0-9a-fA-F]{32,200}$")


class DeviceStore:
    """Registered APNs device tokens, persisted as JSON ({token: {"sandbox": bool}})."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._data: dict[str, dict[str, bool]] = {}
        if path.exists():
            self._data = json.loads(path.read_text())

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

    def add(self, token: str, sandbox: bool) -> None:
        with self._lock:
            self._data[token.lower()] = {"sandbox": sandbox}
            self._save()

    def remove(self, token: str) -> None:
        with self._lock:
            if self._data.pop(token.lower(), None) is not None:
                self._save()

    def all(self) -> list[tuple[str, bool]]:
        with self._lock:
            return [(t, v["sandbox"]) for t, v in self._data.items()]
