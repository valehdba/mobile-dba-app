import json
from pathlib import Path

import pytest
import yaml
from fastapi.testclient import TestClient

from app.audit import AuditLog, verify
from app.models import DBSession
from app.users import User, UserDirectory, hash_token, main as users_cli


class FakeAdapter:
    def __init__(self) -> None:
        self.killed: list[tuple[str, str]] = []

    def list_sessions(self) -> list[DBSession]:
        return [DBSession(id="42", user="etl", database="app", state="active", duration_seconds=900,
                          query="SELECT secret FROM customers")]

    def kill(self, session_id: str, mode: str) -> str:
        self.killed.append((session_id, mode))
        return f"killed {session_id}"


def _user(name: str, role: str, tok: str, targets: list[str] | None = None) -> dict:
    return {"name": name, "role": role, "targets": targets or ["*"], "token_sha256": hash_token(tok)}


@pytest.fixture
def env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    def target(i: str) -> dict:
        return {"id": i, "name": i.upper(), "kind": "postgres", "user": "u", "password_env": "X",
                "host": "h", "database": "d", "allow_kill": True}

    (tmp_path / "targets.yaml").write_text(yaml.safe_dump({"targets": [
        target("pg1"), {**target("pg2"), "expected_standbys": ["replica-1", "10.0.0.9"]},
        {**target("pg3"), "require_kill_proof": True}]}))
    (tmp_path / "users.yaml").write_text(yaml.safe_dump({"users": [
        _user("alice", "operator", "tok-alice"),
        _user("bob", "viewer", "tok-bob"),
        _user("carol", "operator", "tok-carol", ["pg2"]),
        _user("dave", "operator", "tok-dave"),
    ]}))
    monkeypatch.setenv("MOBILE_DBA_TARGETS", str(tmp_path / "targets.yaml"))
    monkeypatch.setenv("MOBILE_DBA_USERS", str(tmp_path / "users.yaml"))
    monkeypatch.setenv("MOBILE_DBA_STATE_DIR", str(tmp_path))
    import app.main as m

    for fn in (m.targets, m.directory, m.audit_log, m.devices, m.keys, m.enroll_codes, m.challenges):
        fn.cache_clear()
    fake = FakeAdapter()
    monkeypatch.setattr(m, "adapter_for", lambda t: fake)
    return TestClient(m.app), fake, tmp_path


def H(tok: str) -> dict:
    return {"Authorization": f"Bearer {tok}"}


def audit_rows(tmp: Path) -> list[dict]:
    return [json.loads(line) for line in (tmp / "audit.jsonl").read_text().splitlines()]


KILL = "/api/targets/pg1/sessions/42/kill"
REAL = {"mode": "terminate", "confirm": True, "dry_run": False}


def test_bad_or_missing_token_is_401_and_audited(env):
    client, _, tmp = env
    assert client.get("/api/targets").status_code == 401
    assert client.get("/api/targets", headers=H("nope")).status_code == 401
    rows = audit_rows(tmp)
    assert [r["outcome"] for r in rows] == ["failed", "failed"] and rows[0]["action"] == "auth"
    assert "nope" not in (tmp / "audit.jsonl").read_text()  # never log presented tokens


def test_viewer_cannot_kill_and_sees_kill_disabled(env):
    client, fake, tmp = env
    assert client.post(KILL, json=REAL, headers=H("tok-bob")).status_code == 403
    assert fake.killed == []
    assert audit_rows(tmp)[-1]["reason"] == "role"
    targets = client.get("/api/targets", headers=H("tok-bob")).json()
    assert all(t["allow_kill"] is False for t in targets)


def test_operator_dry_run_then_real_kill_is_audited(env):
    client, fake, tmp = env
    r = client.post(KILL, json={"mode": "terminate"}, headers=H("tok-alice"))  # defaults: dry run
    assert r.status_code == 200 and r.json()["executed"] is False and fake.killed == []

    r = client.post(KILL, json=REAL, headers=H("tok-alice"))
    assert r.status_code == 200 and r.json()["executed"] is True
    assert fake.killed == [("42", "terminate")]

    rows = audit_rows(tmp)
    assert [(x["action"], x["outcome"]) for x in rows] == [
        ("kill", "dry_run"), ("kill", "attempt"), ("kill", "executed")]
    assert all(x["user"] == "alice" and x["target"] == "pg1" and x["session"] == "42" for x in rows)
    assert "secret" not in (tmp / "audit.jsonl").read_text()  # no SQL text in the audit log
    assert verify(tmp / "audit.jsonl") == (True, "ok")


def test_target_allowlist_hides_other_targets(env):
    client, fake, _ = env
    assert [t["id"] for t in client.get("/api/targets", headers=H("tok-carol")).json()] == ["pg2"]
    assert client.get("/api/targets/pg1/sessions", headers=H("tok-carol")).status_code == 404
    assert client.post(KILL, json=REAL, headers=H("tok-carol")).status_code == 404
    assert fake.killed == []


def test_device_ownership(env):
    client, _, _ = env
    tok = "ab" * 32
    assert client.put("/api/devices", json={"token": tok}, headers=H("tok-alice")).status_code == 204
    import app.main as m

    assert m.devices().all() == [(tok, False, "alice")]
    client.delete(f"/api/devices/{tok}", headers=H("tok-bob"))  # not bob's: ignored
    assert len(m.devices().all()) == 1
    client.delete(f"/api/devices/{tok}", headers=H("tok-alice"))
    assert m.devices().all() == []


def test_revoke_is_immediate_without_restart(env):
    client, _, tmp = env
    assert client.get("/api/targets", headers=H("tok-bob")).status_code == 200
    rows = yaml.safe_load((tmp / "users.yaml").read_text())["users"]
    (tmp / "users.yaml").write_text(yaml.safe_dump({"users": [r for r in rows if r["name"] != "bob"]}))
    import os, time

    os.utime(tmp / "users.yaml", (time.time() + 5, time.time() + 5))  # ensure mtime changes
    assert client.get("/api/targets", headers=H("tok-bob")).status_code == 401


def test_audit_chain_detects_edit_and_deletion(tmp_path: Path):
    log = AuditLog(tmp_path / "a.jsonl")
    for i in range(3):
        log.record(user="alice", action="kill", outcome="executed", session=str(i))
    assert verify(log.path) == (True, "ok")
    assert AuditLog(log.path)._last == json.loads(log.path.read_text().splitlines()[-1])["hash"]  # resumes chain

    lines = log.path.read_text().splitlines()
    log.path.write_text("\n".join([lines[0], lines[1].replace('"alice"', '"mallory"'), lines[2]]) + "\n")
    assert verify(log.path)[0] is False
    log.path.write_text("\n".join([lines[0], lines[2]]) + "\n")
    assert verify(log.path)[0] is False


def test_users_cli_add_list_revoke(tmp_path: Path, monkeypatch, capsys):
    monkeypatch.setenv("MOBILE_DBA_USERS", str(tmp_path / "users.yaml"))
    assert users_cli(["add", "dave", "--role", "operator", "--targets", "pg1,pg2"]) == 0
    token = capsys.readouterr().out.strip().splitlines()[-1]
    assert users_cli(["add", "dave"]) == 1  # duplicate refused
    assert users_cli(["add", "Bad Name"]) == 2
    raw = (tmp_path / "users.yaml").read_text()
    assert token not in raw and hash_token(token) in raw  # only the hash is stored
    assert oct((tmp_path / "users.yaml").stat().st_mode & 0o777) == "0o600"

    d = UserDirectory(tmp_path / "users.yaml")
    assert d.authenticate(token) == User("dave", "operator", ("pg1", "pg2"))
    assert d.authenticate("wrong") is None
    assert users_cli(["revoke", "dave"]) == 0


def test_lock_tree_endpoint_and_access(env):
    client, fake, _ = env
    fake.list_sessions = lambda: [
        DBSession(id="1", user="app", state="idle in transaction", duration_seconds=700),
        DBSession(id="2", user="etl", state="active", duration_seconds=90, blocked_by=["1"]),
    ]
    r = client.get("/api/targets/pg1/lock-tree", headers=H("tok-bob"))  # viewers may read
    assert r.status_code == 200
    (root,) = r.json()
    assert root["session"]["id"] == "1" and root["descendants"] == 1
    assert root["children"][0]["session"]["id"] == "2" and root["children"][0]["children"] == []
    assert client.get("/api/targets/pg1/lock-tree", headers=H("tok-carol")).status_code == 404
    assert client.get("/api/targets/pg1/lock-tree").status_code == 401


def test_wait_events_endpoint_validation_and_oracle_501(env):
    client, fake, _ = env
    fake.wait_samples = lambda samples, interval_ms: [[("Lock", "relation", 2)]] * samples
    r = client.get("/api/targets/pg1/wait-events?samples=4&interval_ms=100", headers=H("tok-bob"))
    assert r.status_code == 200
    body = r.json()
    assert body["samples"] == 4 and body["avg_active_sessions"] == 2.0 and body["groups"][0]["wait_type"] == "Lock"
    assert client.get("/api/targets/pg1/wait-events?samples=50&interval_ms=500", headers=H("tok-bob")).status_code == 422
    assert client.get("/api/targets/pg1/wait-events?samples=0", headers=H("tok-bob")).status_code == 422
    assert client.get("/api/targets/pg1/wait-events", headers=H("tok-carol")).status_code == 404  # not her target
    assert client.get("/api/targets/pg1/wait-events").status_code == 401

    del fake.wait_samples  # back to the class default, which is what the Oracle adapter has
    from app.db.base import Adapter
    fake.wait_samples = lambda s, i: Adapter.wait_samples(fake, s, i)
    r = client.get("/api/targets/pg1/wait-events", headers=H("tok-bob"))
    assert r.status_code == 501 and "not available" in r.json()["detail"]


def test_replication_endpoint_and_oracle_501(env):
    from app.db.base import Adapter
    from app.db.replication import build_status

    client, fake, _ = env
    fake.replication_status = lambda: build_status("primary", [], [], None)
    r = client.get("/api/targets/pg1/replication", headers=H("tok-bob"))
    assert r.status_code == 200 and r.json() == {"role": "primary", "severity": "ok", "replicas": [], "slots": [], "standby": None,
                                                 "missing": []}
    assert client.get("/api/targets/pg1/replication", headers=H("tok-carol")).status_code == 404
    assert client.get("/api/targets/pg1/replication").status_code == 401

    fake.replication_status = lambda: Adapter.replication_status(fake)  # the default every non-PostgreSQL adapter has
    r = client.get("/api/targets/pg1/replication", headers=H("tok-bob"))
    assert r.status_code == 501 and "not available" in r.json()["detail"]


def test_top_sql_endpoint_params_validation_and_501(env):
    from app.db.base import Adapter
    from app.models import TopSql

    client, fake, _ = env
    seen = {}

    def fake_top_sql(order_by, limit, min_calls, include_monitoring, database):
        seen.update(order_by=order_by, limit=limit, min_calls=min_calls, mon=include_monitoring, db=database)
        return TopSql(available=False, order_by=order_by, reason="not installed")

    fake.top_sql = fake_top_sql
    r = client.get("/api/targets/pg1/top-sql", headers=H("tok-bob"))  # defaults
    assert r.status_code == 200 and r.json()["available"] is False and r.json()["reason"] == "not installed"
    assert seen == {"order_by": "total_time", "limit": 20, "min_calls": 1, "mon": False, "db": None}
    client.get("/api/targets/pg1/top-sql?order_by=temp&limit=5&min_calls=10&include_monitoring=true&database=app",
               headers=H("tok-bob"))
    assert seen == {"order_by": "temp", "limit": 5, "min_calls": 10, "mon": True, "db": "app"}

    for bad in ("order_by=name;DROP", "order_by=query", "limit=0", "limit=101", "min_calls=0", f"database={'x' * 64}"):
        assert client.get(f"/api/targets/pg1/top-sql?{bad}", headers=H("tok-bob")).status_code == 422, bad
    assert client.get("/api/targets/pg1/top-sql", headers=H("tok-carol")).status_code == 404  # not her target
    assert client.get("/api/targets/pg1/top-sql").status_code == 401

    fake.top_sql = lambda *a: Adapter.top_sql(fake, *a)  # the default every non-PostgreSQL adapter has
    r = client.get("/api/targets/pg1/top-sql", headers=H("tok-bob"))
    assert r.status_code == 501 and "not available" in r.json()["detail"]


def test_top_sql_accepts_new_orderings_and_maps_unsupported_to_422(env):
    from app.db.base import UnsupportedOrder
    from app.models import TopSql

    client, fake, _ = env
    fake.top_sql = lambda order_by, *a: TopSql(available=True, order_by=order_by, source="v$sqlstats")
    for order in ("cpu", "gets"):  # valid API values (Oracle: cpu; both engines: gets)
        r = client.get(f"/api/targets/pg1/top-sql?order_by={order}", headers=H("tok-bob"))
        assert r.status_code == 200 and r.json()["order_by"] == order and r.json()["source"] == "v$sqlstats"

    def unsupported(*a):
        raise UnsupportedOrder("order_by 'wal' is not available for Oracle")

    fake.top_sql = unsupported
    r = client.get("/api/targets/pg1/top-sql?order_by=wal", headers=H("tok-bob"))
    assert r.status_code == 422 and "not available for Oracle" in r.json()["detail"]


def test_replication_endpoint_marks_expected_standbys_that_are_missing(env):
    from app.db.replication import build_status

    client, fake, _ = env
    replica = {"name": "replica-1", "client": "10.0.0.2", "state": "streaming", "sync_state": "async",
               "sent_lag_bytes": 0, "write_lag_bytes": 0, "flush_lag_bytes": 0, "replay_lag_bytes": 0,
               "write_lag_seconds": None, "flush_lag_seconds": None, "replay_lag_seconds": None}
    fake.replication_status = lambda: build_status("primary", [replica], [], None)
    j = client.get("/api/targets/pg2/replication", headers=H("tok-bob")).json()  # pg2 expects replica-1 and 10.0.0.9
    assert j["missing"] == ["10.0.0.9"] and j["severity"] == "critical"  # replica-1 is connected; the other is not
    assert client.get("/api/targets/pg1/replication", headers=H("tok-bob")).json()["missing"] == []  # pg1 expects nothing


# ---- kill approval proofs (Secure Enclave key, Face ID) -------------------------------------------------------------------

from test_proof import Phone  # noqa: E402  (the stand-in iPhone)

KILL3 = "/api/targets/pg3/sessions/42/kill"
CH3 = "/api/targets/pg3/sessions/42/kill-challenge"


def enroll(client, m, user_token: str, user: str, phone: Phone, label: str = "Test iPhone") -> str:
    code = m.enroll_codes().issue(user)
    r = client.post("/api/me/keys", json={"code": code, "public_key": phone.pub, "label": label}, headers=H(user_token))
    assert r.status_code == 200, r.text
    return r.json()["key_id"]


def signed_kill(client, phone: Phone, kid: str, token: str, session="42", mode="terminate", target="pg3", sign_session=None):
    ch = client.post(f"/api/targets/{target}/sessions/{sign_session or session}/kill-challenge", json={"mode": mode},
                     headers=H(token)).json()
    proof = {"challenge_id": ch["challenge_id"], "key_id": kid, "signature": phone.sign(ch["message"])}
    return client.post(f"/api/targets/{target}/sessions/{session}/kill",
                       json={"mode": mode, "confirm": True, "dry_run": False, "proof": proof}, headers=H(token)), ch, proof


def test_enrollment_needs_the_admin_code_a_stolen_token_is_not_enough(env):
    import app.main as m

    client, _, tmp = env
    phone = Phone()
    r = client.post("/api/me/keys", json={"code": "guess-guess-guess", "public_key": phone.pub}, headers=H("tok-alice"))
    assert r.status_code == 403 and m.keys().all() == []  # the token alone enrolls nothing
    code = m.enroll_codes().issue("alice")
    assert client.post("/api/me/keys", json={"code": code, "public_key": phone.pub}, headers=H("tok-bob")).status_code == 403  # bound to alice
    ok = client.post("/api/me/keys", json={"code": code, "public_key": phone.pub, "label": "Valeh's iPhone"}, headers=H("tok-alice"))
    assert ok.status_code == 200
    kid = ok.json()["key_id"]
    assert client.get("/api/me", headers=H("tok-alice")).json() == {"name": "alice", "role": "operator", "key_ids": [kid]}
    assert client.post("/api/me/keys", json={"code": code, "public_key": phone.pub}, headers=H("tok-alice")).status_code == 403  # spent
    bad = client.post("/api/me/keys", json={"code": m.enroll_codes().issue("alice"), "public_key": "AAAA"}, headers=H("tok-alice"))
    assert bad.status_code == 422  # a malformed key is rejected before the code is consumed
    audit = [json.loads(line) for line in (tmp / "audit.jsonl").read_text().splitlines()]
    assert [a["outcome"] for a in audit if a["action"] == "key_enroll"] == ["denied", "denied", "ok", "denied", "rejected"]
    assert phone.pub not in (tmp / "audit.jsonl").read_text()  # public keys are not written to the audit log either


def test_wrong_enrollment_codes_lock_the_user_out(env):
    import app.main as m
    from app.proof import MAX_ENROLL_FAILURES

    client, _, _ = env
    phone = Phone()
    for _ in range(MAX_ENROLL_FAILURES):
        assert client.post("/api/me/keys", json={"code": "wrong-code-123", "public_key": phone.pub}, headers=H("tok-alice")).status_code == 403
    good = m.enroll_codes().issue("alice")
    r = client.post("/api/me/keys", json={"code": good, "public_key": phone.pub}, headers=H("tok-alice"))
    assert r.status_code == 429 and m.keys().all() == []  # even the right code is refused while locked
    assert client.post("/api/me/keys", json={"code": m.enroll_codes().issue("dave"), "public_key": phone.pub},
                       headers=H("tok-dave")).status_code == 200  # other users are unaffected


def test_target_flag_is_reported_per_user(env):
    client, _, _ = env
    by = lambda tok: {t["id"]: t for t in client.get("/api/targets", headers=H(tok)).json()}  # noqa: E731
    assert by("tok-alice")["pg3"]["kill_requires_proof"] is True and by("tok-alice")["pg1"]["kill_requires_proof"] is False
    assert by("tok-bob")["pg3"]["kill_requires_proof"] is False  # a viewer cannot kill at all, so nothing is required of them


def test_kill_on_a_proof_target_needs_the_phone(env):
    import app.main as m

    client, fake, tmp = env
    phone = Phone()
    kid = enroll(client, m, "tok-alice", "alice", phone)

    no_proof = {"mode": "terminate", "confirm": True, "dry_run": False}
    r = client.post(KILL3, json=no_proof, headers=H("tok-alice"))  # the stolen-token scenario
    assert r.status_code == 403 and "device-signed" in r.json()["detail"] and fake.killed == []
    assert client.post(KILL3, json={"mode": "terminate"}, headers=H("tok-alice")).status_code == 200  # a dry run needs no proof

    r, ch, proof = signed_kill(client, phone, kid, "tok-alice")
    assert r.status_code == 200 and r.json()["executed"] and fake.killed == [("42", "terminate")]

    again = client.post(KILL3, json={**no_proof, "proof": proof}, headers=H("tok-alice"))  # replaying the same proof
    assert again.status_code == 403 and "unknown_or_used_challenge" in again.json()["detail"] and len(fake.killed) == 1

    rows = [json.loads(line) for line in (tmp / "audit.jsonl").read_text().splitlines()]
    kills = [(a["outcome"], a.get("reason"), a.get("proof")) for a in rows if a["action"] == "kill"]
    assert kills == [("denied", "proof_missing", None), ("dry_run", None, None), ("attempt", None, "verified"),
                     ("executed", None, "verified"), ("denied", "proof_unknown_or_used_challenge", None)]
    executed = next(a for a in rows if a["action"] == "kill" and a["outcome"] == "executed")
    assert executed["key"] == kid and executed["user"] == "alice"
    text = (tmp / "audit.jsonl").read_text()
    assert proof["signature"] not in text and ch["message"] not in text  # neither the signature nor the nonce is logged
    from app.audit import verify
    assert verify(tmp / "audit.jsonl")[0] is True


def test_proofs_that_are_wrong_are_refused_and_nothing_is_killed(env):
    import app.main as m

    client, fake, _ = env
    fake.list_sessions = lambda: [DBSession(id="42", user="etl", state="active", duration_seconds=900),
                                  DBSession(id="43", user="etl", state="active", duration_seconds=900)]
    alice, mallory = Phone(), Phone()
    kid = enroll(client, m, "tok-alice", "alice", alice)
    dave_kid = enroll(client, m, "tok-dave", "dave", mallory)

    # signature made by a key that is not the enrolled one
    ch = client.post(CH3, json={"mode": "terminate"}, headers=H("tok-alice")).json()
    forged = {"challenge_id": ch["challenge_id"], "key_id": kid, "signature": mallory.sign(ch["message"])}
    r = client.post(KILL3, json={"mode": "terminate", "confirm": True, "dry_run": False, "proof": forged}, headers=H("tok-alice"))
    assert r.status_code == 403 and "bad_signature" in r.json()["detail"]

    # a valid proof for session 42 used to kill session 43
    r, *_ = signed_kill(client, alice, kid, "tok-alice", session="43", sign_session="42")
    assert r.status_code == 403 and "challenge_mismatch" in r.json()["detail"]

    # a valid proof for mode cancel used for terminate
    ch = client.post(CH3, json={"mode": "cancel"}, headers=H("tok-alice")).json()
    proof = {"challenge_id": ch["challenge_id"], "key_id": kid, "signature": alice.sign(ch["message"])}
    r = client.post(KILL3, json={"mode": "terminate", "confirm": True, "dry_run": False, "proof": proof}, headers=H("tok-alice"))
    assert r.status_code == 403 and "challenge_mismatch" in r.json()["detail"]

    # another user presents alice's key id: dave's challenge, alice's key
    ch = client.post(CH3, json={"mode": "terminate"}, headers=H("tok-dave")).json()
    proof = {"challenge_id": ch["challenge_id"], "key_id": kid, "signature": mallory.sign(ch["message"])}
    r = client.post(KILL3, json={"mode": "terminate", "confirm": True, "dry_run": False, "proof": proof}, headers=H("tok-dave"))
    assert r.status_code == 403 and "unknown_key" in r.json()["detail"]

    # alice's challenge, signed correctly, but presented by dave
    ch = client.post(CH3, json={"mode": "terminate"}, headers=H("tok-alice")).json()
    proof = {"challenge_id": ch["challenge_id"], "key_id": dave_kid, "signature": mallory.sign(ch["message"])}
    r = client.post(KILL3, json={"mode": "terminate", "confirm": True, "dry_run": False, "proof": proof}, headers=H("tok-dave"))
    assert r.status_code == 403 and "challenge_mismatch" in r.json()["detail"]

    # a revoked key
    m.keys().revoke(kid)
    r, *_ = signed_kill(client, alice, kid, "tok-alice")
    assert r.status_code == 403 and "unknown_key" in r.json()["detail"]
    assert fake.killed == []  # not one of those got through


def test_challenge_endpoint_rules(env):
    client, _, _ = env
    assert client.post(CH3, json={"mode": "terminate"}, headers=H("tok-bob")).status_code == 403  # viewers cannot kill
    assert client.post(CH3, json={"mode": "terminate"}, headers=H("tok-carol")).status_code == 404  # not carol's target
    assert client.post(CH3, json={"mode": "terminate"}).status_code == 401
    assert client.post("/api/targets/pg3/sessions/4;2/kill-challenge", json={}, headers=H("tok-alice")).status_code == 422
    r = client.post(CH3, json={}, headers=H("tok-alice"))  # default mode is cancel
    assert r.status_code == 200 and r.json()["expires_in"] == 60
    assert r.json()["message"].startswith("mobile-dba-kill-v1\nuser:alice\ntarget:pg3\nsession:42\nmode:cancel\nnonce:")


def test_a_target_without_the_requirement_is_unchanged(env):
    client, fake, _ = env
    r = client.post("/api/targets/pg1/sessions/42/kill", json={"mode": "terminate", "confirm": True, "dry_run": False},
                    headers=H("tok-alice"))
    assert r.status_code == 200 and fake.killed == [("42", "terminate")]  # no proof needed where it is not required


def test_users_cli_enroll_code_keys_and_revoke(env, monkeypatch, capsys):
    import app.main as m
    from app.users import main as users_cli

    client, _, tmp = env
    monkeypatch.setenv("MOBILE_DBA_USERS", str(tmp / "users.yaml"))
    assert users_cli(["enroll-code", "nobody"]) == 1
    assert users_cli(["enroll-code", "alice", "--ttl", "300"]) == 0
    code = capsys.readouterr().out.strip().splitlines()[-1]
    phone = Phone()
    r = client.post("/api/me/keys", json={"code": code, "public_key": phone.pub, "label": "cli"}, headers=H("tok-alice"))
    assert r.status_code == 200  # a code issued by the CLI works in the running gateway
    kid = r.json()["key_id"]
    assert users_cli(["keys"]) == 0 and kid in capsys.readouterr().out
    assert users_cli(["revoke-key", kid]) == 0 and users_cli(["revoke-key", kid]) == 1
    assert m.keys().get(kid) is None
    enroll(client, m, "tok-alice", "alice", Phone())
    assert users_cli(["revoke", "alice"]) == 0 and "enrolled phone key" in capsys.readouterr().out
    assert m.keys().for_user("alice") == []


def test_require_kill_proof_must_be_a_boolean(tmp_path: Path):
    from app.config import load_targets

    p = tmp_path / "t.yaml"
    p.write_text(yaml.safe_dump({"targets": [{"id": "t", "name": "T", "kind": "postgres", "user": "u", "password_env": "X",
                                              "require_kill_proof": "yes"}]}))
    with pytest.raises(ValueError, match="true or false"):
        load_targets(str(p))
