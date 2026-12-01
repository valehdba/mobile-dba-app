"""Kill-approval proofs: the crypto, the stores, and every way a proof can be wrong."""
import base64
import hashlib
import json
import os
import stat
import time
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, utils
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

from app.proof import (CHALLENGE_TTL, MAX_ENROLL_FAILURES, ChallengeStore, EnrollCodes, KeyStore, check_proof, key_id_of,
                       kill_message, parse_public_key, verify_signature)


class Phone:
    """Stands in for the iPhone: a P-256 key, its public key the way iOS exports it (X9.63), DER ECDSA signatures."""

    def __init__(self) -> None:
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.raw_pub = self.key.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
        self.pub = base64.b64encode(self.raw_pub).decode()

    def sign(self, message: str, algorithm=hashes.SHA256()) -> str:
        return base64.b64encode(self.key.sign(message.encode(), ec.ECDSA(algorithm))).decode()


def test_public_key_parsing_accepts_x963_and_rejects_everything_else():
    p = Phone()
    raw, key = parse_public_key(p.pub)
    assert raw == p.raw_pub and len(raw) == 65 and raw[0] == 4 and key.curve.name == "secp256r1"
    compressed = base64.b64encode(p.key.public_key().public_bytes(Encoding.X962, PublicFormat.CompressedPoint)).decode()
    off_curve = base64.b64encode(b"\x04" + b"\x01" * 64).decode()
    for bad, why in ((compressed, "uncompressed"), (base64.b64encode(p.raw_pub[:-1]).decode(), "65 bytes"),
                     ("not base64!!", "base64"), (base64.b64encode(b"\x05" + p.raw_pub[1:]).decode(), "uncompressed")):
        with pytest.raises(ValueError, match=why):
            parse_public_key(bad)
    with pytest.raises(ValueError):  # a well-formed point that is not on the curve
        parse_public_key(off_curve)


def test_signature_verification_accepts_der_and_rejects_everything_else():
    a, b = Phone(), Phone()
    msg = "approve this"
    sig = a.sign(msg)
    assert verify_signature(a.pub, msg.encode(), sig) is True
    assert verify_signature(a.pub, b"approve that", sig) is False  # tampered message
    assert verify_signature(b.pub, msg.encode(), sig) is False  # someone else's key
    assert verify_signature(a.pub, msg.encode(), a.sign(msg, hashes.SHA384())) is False  # wrong hash
    r, s = utils.decode_dss_signature(base64.b64decode(sig))
    raw_rs = base64.b64encode(r.to_bytes(32, "big") + s.to_bytes(32, "big")).decode()
    assert verify_signature(a.pub, msg.encode(), raw_rs) is False  # raw r||s is not what iOS produces: DER only
    for garbage in ("", "AAAA", "%%%", base64.b64encode(os.urandom(70)).decode()):
        assert verify_signature(a.pub, msg.encode(), garbage) is False
    assert verify_signature("junk", msg.encode(), sig) is False  # a bad stored key never raises


def test_key_id_and_message_format_are_stable():
    p = Phone()
    assert key_id_of(p.raw_pub) == hashlib.sha256(p.raw_pub).hexdigest()[:16]
    assert kill_message("alice", "pg1", "42", "terminate", "N0nce", 1700000060) == (
        "mobile-dba-kill-v1\nuser:alice\ntarget:pg1\nsession:42\nmode:terminate\nnonce:N0nce\nexpires:1700000060")


def test_keystore_persists_revokes_and_notices_changes_by_another_process(tmp_path: Path):
    path = tmp_path / "keys.json"
    ks, p = KeyStore(path), Phone()
    kid = ks.add("alice", p.pub, "Valeh's iPhone")
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert KeyStore(path).get(kid).user == "alice" and KeyStore(path).for_user("alice")[0].label == "Valeh's iPhone"
    assert ks.get("nope") is None and ks.for_user("bob") == []
    other = KeyStore(path)  # "the admin CLI" in another process
    assert other.revoke(kid) is True and other.revoke(kid) is False
    assert ks.get(kid) is None  # the running gateway sees the revocation without a restart
    a, b = ks.add("alice", Phone().pub), ks.add("alice", Phone().pub)
    ks.add("bob", Phone().pub)
    assert ks.revoke_user("alice") == 2 and ks.get(a) is None and ks.get(b) is None and len(ks.all()) == 1
    with pytest.raises(ValueError):
        ks.add("alice", "not a key")


def test_enrollment_codes_are_single_use_user_bound_expiring_hashed_and_lock_out_guessers(tmp_path: Path):
    path = tmp_path / "codes.json"
    codes = EnrollCodes(path)
    code = codes.issue("alice", ttl=600)
    assert code not in path.read_text()  # only a hash is stored
    assert codes.consume("bob", code) is False  # bound to alice
    assert codes.consume("alice", "wrong-code-value") is False
    assert codes.consume("alice", code) is True and codes.consume("alice", code) is False  # once
    expired = codes.issue("alice", ttl=-1)
    assert codes.consume("alice", expired) is False
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    for _ in range(MAX_ENROLL_FAILURES):
        assert codes.locked("alice") is False
        codes.record_failure("alice")
    assert codes.locked("alice") is True and codes.locked("bob") is False


def test_challenges_are_single_use_and_expired_ones_are_purged():
    store = ChallengeStore()
    ch = store.issue("alice", "pg1", "42", "cancel")
    assert ch.expires - int(time.time()) in (CHALLENGE_TTL, CHALLENGE_TTL - 1) and ch.message.startswith("mobile-dba-kill-v1\n")
    assert store.take(ch.id) == ch and store.take(ch.id) is None
    old = store.issue("alice", "pg1", "42", "cancel", now=time.time() - 3600)
    store.issue("alice", "pg1", "43", "cancel")  # issuing purges expired entries
    assert store.take(old.id) is None
    assert len({store.issue("a", "t", "1", "cancel").nonce for _ in range(50)}) == 50


@pytest.fixture
def rig(tmp_path: Path):
    keys, challenges, phone = KeyStore(tmp_path / "k.json"), ChallengeStore(), Phone()
    kid = keys.add("alice", phone.pub)

    def attempt(*, user="alice", target="pg1", session="42", mode="terminate", sign_as=phone, key=kid, now=None,
                issue_for=("alice", "pg1", "42", "terminate"), tamper=False):
        ch = challenges.issue(*issue_for)
        sig = sign_as.sign(ch.message + ("x" if tamper else ""))
        return check_proof(ch.id, key, sig, user=user, target=target, session=session, mode=mode, keys=keys,
                           challenges=challenges, now=now), ch

    return attempt, keys, challenges, phone, kid


def test_proof_accepts_exactly_the_right_signature(rig):
    attempt, *_ = rig
    (ok, why), _ = attempt()
    assert (ok, why) == (True, "verified")


@pytest.mark.parametrize("kwargs, reason", [
    ({"tamper": True}, "bad_signature"),
    ({"user": "mallory"}, "challenge_mismatch"),
    ({"target": "pg2"}, "challenge_mismatch"),
    ({"session": "43"}, "challenge_mismatch"),
    ({"mode": "cancel"}, "challenge_mismatch"),
    ({"key": "0123456789abcdef"}, "unknown_key"),
    ({"now": time.time() + CHALLENGE_TTL + 5}, "expired"),
])
def test_proof_rejections(rig, kwargs, reason):
    attempt, *_ = rig
    (ok, why), _ = attempt(**kwargs)
    assert (ok, why) == (False, reason)


def test_another_users_key_and_a_revoked_key_are_rejected(rig):
    attempt, keys, _, _, kid = rig
    eve = Phone()
    eve_kid = keys.add("eve", eve.pub)
    (ok, why), _ = attempt(sign_as=eve, key=eve_kid)  # eve's valid key, used for alice's kill
    assert (ok, why) == (False, "unknown_key")
    keys.revoke(kid)
    (ok, why), _ = attempt()
    assert (ok, why) == (False, "unknown_key")


def test_a_challenge_gets_one_attempt_even_a_failed_one_burns_it(rig):
    attempt, keys, challenges, phone, kid = rig
    ch = challenges.issue("alice", "pg1", "42", "terminate")
    good = phone.sign(ch.message)
    bad = check_proof(ch.id, kid, phone.sign(ch.message + "x"), user="alice", target="pg1", session="42", mode="terminate",
                      keys=keys, challenges=challenges)
    assert bad == (False, "bad_signature")
    again = check_proof(ch.id, kid, good, user="alice", target="pg1", session="42", mode="terminate", keys=keys,
                        challenges=challenges)  # the correct signature, but the challenge is spent
    assert again == (False, "unknown_or_used_challenge")


def test_replay_of_a_valid_proof_fails(rig):
    attempt, keys, challenges, phone, kid = rig
    ch = challenges.issue("alice", "pg1", "42", "terminate")
    sig = phone.sign(ch.message)
    args = dict(user="alice", target="pg1", session="42", mode="terminate", keys=keys, challenges=challenges)
    assert check_proof(ch.id, kid, sig, **args) == (True, "verified")
    assert check_proof(ch.id, kid, sig, **args) == (False, "unknown_or_used_challenge")
