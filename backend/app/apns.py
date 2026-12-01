from __future__ import annotations

import logging
import os
import time
from dataclasses import dataclass
from pathlib import Path

import httpx
import jwt

log = logging.getLogger("mobile-dba.apns")

# Reasons after which the device token will never work again and should be dropped.
_DEAD_TOKEN_REASONS = {"BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"}


@dataclass(frozen=True)
class ApnsConfig:
    key_path: Path
    key_id: str
    team_id: str
    topic: str  # the app's bundle id

    @staticmethod
    def from_env() -> "ApnsConfig | None":
        vals = {k: os.environ.get(k, "") for k in ("APNS_KEY_PATH", "APNS_KEY_ID", "APNS_TEAM_ID", "APNS_TOPIC")}
        if not all(vals.values()):
            return None
        return ApnsConfig(Path(vals["APNS_KEY_PATH"]), vals["APNS_KEY_ID"], vals["APNS_TEAM_ID"], vals["APNS_TOPIC"])


class ApnsClient:
    """Token-based (.p8) APNs over HTTP/2."""

    def __init__(self, cfg: ApnsConfig) -> None:
        self.cfg = cfg
        self._key = cfg.key_path.read_text()
        self._jwt: tuple[str, float] | None = None
        self._http = httpx.AsyncClient(http2=True, timeout=10)

    def _token(self) -> str:
        now = time.time()
        if self._jwt is None or now - self._jwt[1] > 50 * 60:  # APNs wants 20-60 min
            tok = jwt.encode(
                {"iss": self.cfg.team_id, "iat": int(now)},
                self._key,
                algorithm="ES256",
                headers={"kid": self.cfg.key_id},
            )
            self._jwt = (tok, now)
        return self._jwt[0]

    async def send(self, device_token: str, sandbox: bool, title: str, body: str, thread_id: str) -> bool:
        """Returns False when the device token is dead and should be removed."""
        host = "api.sandbox.push.apple.com" if sandbox else "api.push.apple.com"
        payload = {
            "aps": {
                "alert": {"title": title, "body": body},
                "sound": "default",
                "thread-id": thread_id,
                "interruption-level": "time-sensitive",
            }
        }
        resp = await self._http.post(
            f"https://{host}/3/device/{device_token}",
            json=payload,
            headers={
                "authorization": f"bearer {self._token()}",
                "apns-topic": self.cfg.topic,
                "apns-push-type": "alert",
                "apns-priority": "10",
            },
        )
        if resp.status_code == 200:
            return True
        reason = resp.json().get("reason", "") if resp.content else ""
        log.warning("APNs %s %s", resp.status_code, reason)
        return not (resp.status_code == 410 or reason in _DEAD_TOKEN_REASONS)

    async def aclose(self) -> None:
        await self._http.aclose()
