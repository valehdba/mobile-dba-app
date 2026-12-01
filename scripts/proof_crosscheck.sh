#!/usr/bin/env bash
# Prove that what the app's KeyCrypto.swift signs verifies on the gateway (backend/app/proof.py).
#
#   scripts/proof_crosscheck.sh
#
# Compiles ios/MobileDBA/Services/KeyCrypto.swift (the same file the app uses) into a small macOS program, has it create a
# P-256 key and sign a set of messages through Apple's Security framework, then verifies every signature with the gateway's
# own verification code, and checks that tampering, a different key and a different message are all rejected.
# Needs Xcode (swiftc) and backend/.venv. Touches no Keychain (the key is not stored) and no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
PY="$ROOT/backend/.venv/bin/python"
[[ -x "$PY" ]] || { echo "error: backend/.venv missing" >&2; exit 2; }
command -v swiftc >/dev/null || { echo "error: swiftc not found (install Xcode)" >&2; exit 2; }

WORK="$(mktemp -d -t mobile-dba-crosscheck)"
trap '[[ "$WORK" == */mobile-dba-crosscheck* ]] && rm -rf "$WORK"' EXIT

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
// stdout: "PUB <base64 X9.63>", then one "SIG <base64 DER>" per base64-encoded message line read from stdin.
let key = try KeyCrypto.createKey(tag: "crosscheck", secureEnclave: false, permanent: false)
print("PUB", try KeyCrypto.publicKeyX963(of: key).base64EncodedString())
fflush(stdout)
while let line = readLine() {
    guard let message = Data(base64Encoded: line) else { continue }
    print("SIG", try KeyCrypto.sign(message, with: key).base64EncodedString())
    fflush(stdout)
}
SWIFT
swiftc -O -o "$WORK/harness" "$ROOT/ios/MobileDBA/Services/KeyCrypto.swift" "$WORK/main.swift"
echo "compiled KeyCrypto.swift for macOS"

cd "$ROOT/backend"
HARNESS="$WORK/harness" "$PY" - <<'PYEOF'
import base64, os, subprocess, sys
sys.path.insert(0, ".")
from app.proof import kill_message, key_id_of, parse_public_key, verify_signature

def run_harness(messages: list[str]) -> tuple[str, list[str]]:
    proc = subprocess.run([os.environ["HARNESS"]], input="".join(base64.b64encode(m.encode()).decode() + "\n" for m in messages),
                          capture_output=True, text=True, check=True)
    lines = proc.stdout.splitlines()
    assert lines[0].startswith("PUB "), lines
    return lines[0][4:], [x[4:] for x in lines[1:]]

messages = [
    kill_message("alice", "pg-prod-1", "12345", "terminate", "nonce-A", 1_700_000_060),
    kill_message("alice", "ora-1", "219,28527", "cancel", "n2", 1_700_000_061),          # Oracle-style id with a comma
    kill_message("zeynəb.məmmədova", "pg 1", "7", "cancel", "n3", 1_700_000_062),        # non-ASCII user, a space
    "line one\nline two\r\nline three\n\n",                                                # newlines of every kind
    "x" * 5000, "", "\u0000​\U0001F510",                                             # long, empty, odd code points
]
pub, sigs = run_harness(messages)
raw, _ = parse_public_key(pub)
print(f"public key: {len(raw)} bytes, uncompressed X9.63, key id {key_id_of(raw)}")
assert len(sigs) == len(messages)

failures = 0
def check(name, ok):
    global failures
    failures += 0 if ok else 1
    print(f"  {'PASS' if ok else 'FAIL'}  {name}")

for i, (m, s) in enumerate(zip(messages, sigs)):
    check(f"Apple-signed message {i + 1} verifies on the gateway", verify_signature(pub, m.encode(), s))
check("signatures are DER (what the gateway requires), 8 to 72 bytes", all(0x30 == base64.b64decode(s)[0] and 8 <= len(base64.b64decode(s)) <= 72 for s in sigs))
check("a tampered message is rejected", not verify_signature(pub, (messages[0] + " ").encode(), sigs[0]))
check("a signature for one message is rejected on another", not verify_signature(pub, messages[1].encode(), sigs[0]))
pub2, sigs2 = run_harness(messages[:1])
check("a different key is a different public key", pub2 != pub)
check("another key's signature is rejected", not verify_signature(pub, messages[0].encode(), sigs2[0]))
check("...and verifies under its own key", verify_signature(pub2, messages[0].encode(), sigs2[0]))
pub3, twice = run_harness([messages[0], messages[0]])
check("signing the same message twice gives two signatures that both verify", all(verify_signature(pub3, messages[0].encode(), s) for s in twice))
print("CROSS-CHECK", "FAILED" if failures else "PASSED")
sys.exit(1 if failures else 0)
PYEOF
