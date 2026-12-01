"""Server-side proof that a kill was approved on an enrolled phone (Secure Enclave key, Face ID).

Flow
  enroll   An admin issues a one-time code on the gateway host (`python -m app.users enroll-code NAME`). In the app, the
           phone creates a P-256 key in its Secure Enclave (usable only after a Face ID match, never exportable) and
           sends its public key plus the code. The gateway stores the key against that user.
  kill     The app asks for a challenge (single-use, 60 s, bound to user / target / session / mode), signs it with the
           Secure Enclave key (which triggers Face ID), and sends the signature with the kill request. The gateway
           verifies it against the enrolled public key before doing anything.

A leaked bearer token alone cannot enroll a key (that needs the admin-issued code) and cannot sign (that needs the phone and
a Face ID match). Not covered: the gateway cannot verify that an enrolled key really lives in a Secure Enclave (that would need
Apple App Attest); it trusts the admin-issued enrollment code for that.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import json
import os
import secrets
import threading
import time
from dataclasses import dataclass
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

CHALLENGE_TTL = 60  # seconds
ENROLL_TTL = 600  # seconds, default life of an enrollment code
MAX_ENROLL_FAILURES = 5  # wrong codes per user ...
LOCKOUT_SECONDS = 600  # ... within this window lock enrollment for that user


def state_dir() -> Path:
    d = Path(os.environ.get("MOBILE_DBA_STATE_DIR", "."))
    d.mkdir(parents=True, exist_ok=True)
    return d


def _b64(s: str) -> bytes:
    return base64.b64decode(s, validate=True)


def key_id_of(public_key: bytes) -> str:
    return hashlib.sha256(public_key).hexdigest()[:16]


def parse_public_key(b64: str) -> tuple[bytes, ec.EllipticCurvePublicKey]:
    """An iOS `SecKeyCopyExternalRepresentation` public key: the uncompressed X9.63 point (0x04 || X || Y, 65 bytes)."""
    try:
        raw = _b64(b64)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("public key is not valid base64") from exc
    if len(raw) != 65 or raw[0] != 4:
        raise ValueError("expected an uncompressed P-256 point (65 bytes, X9.63)")
    return raw, ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), raw)  # ValueError if not on the curve


def verify_signature(public_key_b64: str, message: bytes, signature_b64: str) -> bool:
    """ECDSA P-256 / SHA-256 over `message`, signature DER-encoded (what iOS `.ecdsaSignatureMessageX962SHA256` produces)."""
    try:
        _, key = parse_public_key(public_key_b64)
        key.verify(_b64(signature_b64), message, ec.ECDSA(hashes.SHA256()))
        return True
    except (ValueError, binascii.Error, InvalidSignature):
        return False


def kill_message(user: str, target: str, session: str, mode: str, nonce: str, expires: int) -> str:
    """What the phone signs. Fixed field order and wording, so there is nothing to canonicalize."""
    return (f"mobile-dba-kill-v1\nuser:{user}\ntarget:{target}\nsession:{session}\nmode:{mode}\n"
            f"nonce:{nonce}\nexpires:{expires}")


def _atomic_write(path: Path, data: dict) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data))
    os.chmod(tmp, 0o600)
    tmp.replace(path)


class _JsonFile:
    """A small JSON document that is re-read when another process (the admin CLI) changes it."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.RLock()
        self._mtime = -1.0
        self._data: dict = {}

    def _sync(self) -> None:
        try:
            mtime = self.path.stat().st_mtime
        except FileNotFoundError:
            self._data, self._mtime = {}, -1.0
            return
        if mtime != self._mtime:
            self._data, self._mtime = json.loads(self.path.read_text()), mtime

    def _save(self) -> None:
        _atomic_write(self.path, self._data)
        self._mtime = self.path.stat().st_mtime


@dataclass(frozen=True)
class EnrolledKey:
    key_id: str
    user: str
    public_key: str  # base64 X9.63
    label: str
    created: float


class KeyStore(_JsonFile):
    @staticmethod
    def default() -> "KeyStore":
        return KeyStore(state_dir() / "keys.json")

    def add(self, user: str, public_key_b64: str, label: str = "") -> str:
        raw, _ = parse_public_key(public_key_b64)
        kid = key_id_of(raw)
        with self._lock:
            self._sync()
            self._data[kid] = {"user": user, "public_key": public_key_b64, "label": label, "created": time.time()}
            self._save()
        return kid

    def get(self, key_id: str) -> EnrolledKey | None:
        with self._lock:
            self._sync()
            d = self._data.get(key_id)
            return EnrolledKey(key_id, d["user"], d["public_key"], d.get("label", ""), d["created"]) if d else None

    def for_user(self, user: str) -> list[EnrolledKey]:
        with self._lock:
            self._sync()
            return [EnrolledKey(k, d["user"], d["public_key"], d.get("label", ""), d["created"])
                    for k, d in self._data.items() if d["user"] == user]

    def all(self) -> list[EnrolledKey]:
        with self._lock:
            self._sync()
            return [EnrolledKey(k, d["user"], d["public_key"], d.get("label", ""), d["created"]) for k, d in self._data.items()]

    def revoke(self, key_id: str) -> bool:
        with self._lock:
            self._sync()
            if self._data.pop(key_id, None) is None:
                return False
            self._save()
            return True

    def revoke_user(self, user: str) -> int:
        with self._lock:
            self._sync()
            gone = [k for k, d in self._data.items() if d["user"] == user]
            for k in gone:
                del self._data[k]
            if gone:
                self._save()
            return len(gone)


class EnrollCodes(_JsonFile):
    """One-time enrollment codes, stored only as hashes. Wrong guesses lock a user out for a while."""

    def __init__(self, path: Path) -> None:
        super().__init__(path)
        self._failures: dict[str, list[float]] = {}

    @staticmethod
    def default() -> "EnrollCodes":
        return EnrollCodes(state_dir() / "enroll_codes.json")

    @staticmethod
    def _hash(code: str) -> str:
        return hashlib.sha256(code.encode()).hexdigest()

    def issue(self, user: str, ttl: int = ENROLL_TTL) -> str:
        code = secrets.token_urlsafe(12)
        with self._lock:
            self._sync()
            now = time.time()
            self._data = {h: e for h, e in self._data.items() if e["expires"] > now}  # forget expired ones
            self._data[self._hash(code)] = {"user": user, "expires": now + ttl}
            self._save()
        return code

    def consume(self, user: str, code: str) -> bool:
        """True once per code, for the user it was issued to, before it expires."""
        with self._lock:
            self._sync()
            h = self._hash(code)
            entry = self._data.get(h)
            if entry is None or entry["user"] != user or entry["expires"] <= time.time():
                return False
            del self._data[h]
            self._save()
            return True

    def locked(self, user: str) -> bool:
        with self._lock:
            now = time.time()
            recent = [t for t in self._failures.get(user, []) if now - t < LOCKOUT_SECONDS]
            self._failures[user] = recent
            return len(recent) >= MAX_ENROLL_FAILURES

    def record_failure(self, user: str) -> None:
        with self._lock:
            self._failures.setdefault(user, []).append(time.time())


@dataclass(frozen=True)
class Challenge:
    id: str
    user: str
    target: str
    session: str
    mode: str
    nonce: str
    expires: int
    message: str


class ChallengeStore:
    """Outstanding kill challenges, in memory. A challenge gets exactly one verification attempt (single worker process)."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._items: dict[str, Challenge] = {}

    def issue(self, user: str, target: str, session: str, mode: str, now: float | None = None) -> Challenge:
        now = time.time() if now is None else now
        nonce = secrets.token_urlsafe(16)
        expires = int(now) + CHALLENGE_TTL
        ch = Challenge(secrets.token_urlsafe(16), user, target, session, mode, nonce, expires,
                       kill_message(user, target, session, mode, nonce, expires))
        with self._lock:
            self._items = {k: c for k, c in self._items.items() if c.expires > now}  # purge expired
            self._items[ch.id] = ch
        return ch

    def take(self, challenge_id: str) -> Challenge | None:
        with self._lock:
            return self._items.pop(challenge_id, None)


def check_proof(challenge_id: str, key_id: str, signature_b64: str, *, user: str, target: str, session: str, mode: str,
                keys: KeyStore, challenges: ChallengeStore, now: float | None = None) -> tuple[bool, str]:
    """Verify a kill approval. Returns (ok, reason); reason is a short code for the audit log."""
    now = time.time() if now is None else now
    ch = challenges.take(challenge_id)  # consumed whatever happens next: one attempt per challenge
    if ch is None:
        return False, "unknown_or_used_challenge"
    if now > ch.expires:
        return False, "expired"
    if (ch.user, ch.target, ch.session, ch.mode) != (user, target, session, mode):
        return False, "challenge_mismatch"
    key = keys.get(key_id)
    if key is None or key.user != user:
        return False, "unknown_key"
    if not verify_signature(key.public_key, ch.message.encode(), signature_b64):
        return False, "bad_signature"
    return True, "verified"
