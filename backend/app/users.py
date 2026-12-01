from __future__ import annotations

import argparse
import hashlib
import hmac
import os
import re
import secrets
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import yaml

NAME_RE = re.compile(r"^[a-z0-9._-]{1,32}$")
ROLES = ("viewer", "operator")


@dataclass(frozen=True)
class User:
    name: str
    role: str  # viewer: read-only. operator: may also cancel/terminate sessions.
    targets: tuple[str, ...] = ("*",)  # target ids this user may see; "*" = all

    @property
    def can_kill(self) -> bool:
        return self.role == "operator"

    def can_access(self, target_id: str) -> bool:
        return "*" in self.targets or target_id in self.targets


def hash_token(token: str) -> str:
    # Tokens are 256-bit random, so a plain fast hash is sufficient (no password stretching needed).
    return hashlib.sha256(token.encode()).hexdigest()


def users_path() -> Path:
    return Path(os.environ.get("MOBILE_DBA_USERS", "users.yaml"))


def _read(path: Path) -> list[dict]:
    if not path.exists():
        return []
    return (yaml.safe_load(path.read_text()) or {}).get("users", [])


def _write(path: Path, rows: list[dict]) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(yaml.safe_dump({"users": rows}, sort_keys=False))
    os.chmod(tmp, 0o600)
    tmp.replace(path)


class UserDirectory:
    """Users loaded from users.yaml. Re-reads the file when it changes, so a revoke is immediate."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or users_path()
        self._mtime = -1.0
        self._entries: list[tuple[User, str]] = []
        self._reload(force=True)
        if not self._entries:
            raise RuntimeError(f"No users in {self.path}. Create one: python -m app.users add NAME --role operator")

    def _reload(self, force: bool = False) -> None:
        try:
            mtime = self.path.stat().st_mtime
        except FileNotFoundError:
            self._entries, self._mtime = [], -1.0
            return
        if not force and mtime == self._mtime:
            return
        entries: list[tuple[User, str]] = []
        for r in _read(self.path):
            if r["role"] not in ROLES:
                raise ValueError(f"user {r['name']}: unknown role {r['role']!r}")
            user = User(r["name"], r["role"], tuple(r.get("targets") or ["*"]))
            entries.append((user, r["token_sha256"]))
        self._entries, self._mtime = entries, mtime

    def authenticate(self, token: str) -> User | None:
        self._reload()
        digest = hash_token(token)
        found: User | None = None
        for user, stored in self._entries:  # no early exit: timing does not reveal which entry matched
            if hmac.compare_digest(digest, stored):
                found = user
        return found

    def get(self, name: str) -> User | None:
        self._reload()
        return next((u for u, _ in self._entries if u.name == name), None)

    def can_access(self, name: str, target_id: str) -> bool:
        user = self.get(name)
        return user is not None and user.can_access(target_id)


# ---- CLI: python -m app.users add|list|revoke ----------------------------------------------


def _cmd_add(args: argparse.Namespace) -> int:
    path = users_path()
    if not NAME_RE.match(args.name):
        print("name must match [a-z0-9._-]{1,32}", file=sys.stderr)
        return 2
    rows = _read(path)
    if any(r["name"] == args.name for r in rows):
        print(f"user {args.name!r} already exists (revoke it first to rotate the token)", file=sys.stderr)
        return 1
    token = secrets.token_urlsafe(32)
    targets = [t for t in args.targets.split(",") if t] or ["*"]
    rows.append({"name": args.name, "role": args.role, "targets": targets, "token_sha256": hash_token(token)})
    _write(path, rows)
    print(f"Created {args.role} {args.name!r} (targets: {', '.join(targets)}) in {path}")
    print("Token (shown once, enter it in the app's Settings):")
    print(token)
    return 0


def _cmd_list(_: argparse.Namespace) -> int:
    for r in _read(users_path()):
        print(f"{r['name']:<20} {r['role']:<9} {','.join(r.get('targets') or ['*'])}")
    return 0


def _cmd_revoke(args: argparse.Namespace) -> int:
    path = users_path()
    rows = _read(path)
    kept = [r for r in rows if r["name"] != args.name]
    if len(kept) == len(rows):
        print(f"no such user {args.name!r}", file=sys.stderr)
        return 1
    _write(path, kept)
    from app.proof import KeyStore  # imported here: the cryptography dependency is only needed for kill proofs

    gone = KeyStore.default().revoke_user(args.name)
    print(f"Revoked {args.name!r}. Takes effect immediately; their devices stop receiving alerts."
          + (f" Also removed {gone} enrolled phone key(s)." if gone else ""))
    return 0


def _cmd_enroll_code(args: argparse.Namespace) -> int:
    if not any(r["name"] == args.name for r in _read(users_path())):
        print(f"no such user {args.name!r}", file=sys.stderr)
        return 1
    from app.proof import EnrollCodes

    code = EnrollCodes.default().issue(args.name, args.ttl)
    print(f"One-time enrollment code for {args.name!r}, valid {args.ttl // 60} min. In the app: Settings > Kill approval >")
    print("enter it and tap Enroll this device. Hand it over out of band (not in the same channel as the token).")
    print(code)
    return 0


def _cmd_keys(args: argparse.Namespace) -> int:
    from app.proof import KeyStore

    for k in sorted(KeyStore.default().all(), key=lambda k: (k.user, k.created)):
        if args.name and k.user != args.name:
            continue
        print(f"{k.key_id}  {k.user:<20} {k.label or '-':<24} enrolled {time.strftime('%Y-%m-%d %H:%M', time.localtime(k.created))}")
    return 0


def _cmd_revoke_key(args: argparse.Namespace) -> int:
    from app.proof import KeyStore

    if not KeyStore.default().revoke(args.key_id):
        print(f"no such key {args.key_id!r}", file=sys.stderr)
        return 1
    print(f"Revoked key {args.key_id}. That phone can no longer approve kills.")
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="python -m app.users")
    sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("add", help="create a user and print their token once")
    a.add_argument("name")
    a.add_argument("--role", choices=ROLES, default="viewer")
    a.add_argument("--targets", default="*", help="comma-separated target ids, default all")
    a.set_defaults(fn=_cmd_add)
    sub.add_parser("list").set_defaults(fn=_cmd_list)
    r = sub.add_parser("revoke")
    r.add_argument("name")
    r.set_defaults(fn=_cmd_revoke)
    e = sub.add_parser("enroll-code", help="issue a one-time code to enroll a user's phone for Face ID kill approval")
    e.add_argument("name")
    e.add_argument("--ttl", type=int, default=600, help="seconds the code stays valid (default 600)")
    e.set_defaults(fn=_cmd_enroll_code)
    k = sub.add_parser("keys", help="list enrolled phone keys")
    k.add_argument("name", nargs="?")
    k.set_defaults(fn=_cmd_keys)
    rk = sub.add_parser("revoke-key", help="revoke one enrolled phone key")
    rk.add_argument("key_id")
    rk.set_defaults(fn=_cmd_revoke_key)
    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    raise SystemExit(main())
