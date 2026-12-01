#!/usr/bin/env bash
# Capture the README screenshots from the real app, running in the iOS Simulator against the demo lab.
#
#   scripts/take_screenshots.sh [--dry-run]
#
# Needs: full Xcode with an iOS Simulator runtime, XcodeGen (brew install xcodegen), local PostgreSQL 14+ binaries,
# and backend/.venv (see README). Starts backend/scripts/demo_lab.py (throwaway primary + standby + gateway on
# localhost), runs the MobileDBAUITests screenshot test, writes docs/screenshots/*.png, then cleans everything up.
# Env overrides: DEVELOPER_DIR, DEVICE_NAME (default "iPhone 17 Pro"), WARMUP (seconds, default 75), OUT_DIR.
# Other UI tests run the same way: UI_TEST=KillProofTests DEMO_ARGS=--require-proof SHOW_AUDIT=1 WARMUP=5 (enrollment code and the
# lab's audit trail are passed through / printed).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
DEVICE_NAME="${DEVICE_NAME:-iPhone 17 Pro}"
UI_TEST="${UI_TEST:-ScreenshotTests}"; DEMO_ARGS="${DEMO_ARGS:-}"; SHOW_AUDIT="${SHOW_AUDIT:-0}"
WARMUP="${WARMUP:-75}"   # sessions must age past the app's 60 s long-running threshold
OUT="${OUT_DIR:-$ROOT/docs/screenshots}"
PY="$ROOT/backend/.venv/bin/python"
DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

die() { echo "error: $*" >&2; exit 2; }
command -v xcodegen >/dev/null || die "XcodeGen not found (brew install xcodegen)"
[[ -x "$PY" ]] || die "backend/.venv missing (python3.12 -m venv backend/.venv && backend/.venv/bin/pip install -r backend/requirements.txt)"
xcodebuild -version >/dev/null 2>&1 || die "Xcode not usable (DEVELOPER_DIR=$DEVELOPER_DIR)"

# Newest installed iOS runtime and the device type matching DEVICE_NAME.
read -r RUNTIME TYPE_ID < <("$PY" - "$DEVICE_NAME" <<'PYEOF'
import json, subprocess, sys
name = sys.argv[1]
j = lambda *a: json.loads(subprocess.run(["xcrun", "simctl", "list", *a, "-j"], capture_output=True, text=True, check=True).stdout)
rts = [r for r in j("runtimes")["runtimes"] if r.get("isAvailable") and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS")]
tys = [t for t in j("devicetypes")["devicetypes"] if t["name"] == name]
if not rts: sys.exit("no iOS Simulator runtime installed (xcodebuild -downloadPlatform iOS)")
if not tys: sys.exit(f"no device type named {name!r}")
rt = sorted(rts, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]
print(rt["identifier"], tys[0]["identifier"])
PYEOF
) || die "no usable simulator runtime / device type"

echo "Simulator: $DEVICE_NAME on $RUNTIME"
echo "Output   : $OUT"
if [[ $DRY_RUN -eq 1 ]]; then echo "Dry run: nothing started."; exit 0; fi

WORK="$(mktemp -d -t mobile-dba-shots)"
UDID=""; DEMO_PID=""; KEEP_WORK=0
cleanup() {
  set +e
  [[ -n "$DEMO_PID" ]] && kill -INT "$DEMO_PID" 2>/dev/null && wait "$DEMO_PID" 2>/dev/null
  if [[ -n "$UDID" ]]; then xcrun simctl shutdown "$UDID" 2>/dev/null; xcrun simctl delete "$UDID" 2>/dev/null; fi
  if [[ $KEEP_WORK -eq 1 ]]; then echo "Logs kept for inspection: $WORK" >&2
  elif [[ "$WORK" == */mobile-dba-shots* ]]; then rm -rf "$WORK"; fi   # only ever delete the directory we created
}
trap cleanup EXIT

UDID="$(xcrun simctl create "MobileDBA Screenshots" "$TYPE_ID" "$RUNTIME")"
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl ui "$UDID" appearance "${APPEARANCE:-dark}"   # README screenshots are dark; APPEARANCE=light for light
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 \
  --cellularMode active --cellularBars 4 --wifiBars 3 >/dev/null

echo "Starting the demo lab ..."
# shellcheck disable=SC2086  (DEMO_ARGS is meant to word-split)
"$PY" "$ROOT/backend/scripts/demo_lab.py" --ready-file "$WORK/ready.json" $DEMO_ARGS >"$WORK/demo.log" 2>&1 &
DEMO_PID=$!
for _ in $(seq 1 90); do
  [[ -s "$WORK/ready.json" ]] && break
  kill -0 "$DEMO_PID" 2>/dev/null || { KEEP_WORK=1; cat "$WORK/demo.log"; die "demo lab exited early (logs kept)"; }
  sleep 1
done
[[ -s "$WORK/ready.json" ]] || { KEEP_WORK=1; tail -20 "$WORK/demo.log"; die "demo lab did not become ready (logs kept)"; }
GATEWAY_URL="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1]))['url'])" "$WORK/ready.json")"
GATEWAY_TOKEN="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1]))['token'])" "$WORK/ready.json")"
ENROLL_CODE="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1])).get('enroll_code') or '')" "$WORK/ready.json")"
STATE_DIR="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1])).get('state_dir') or '')" "$WORK/ready.json")"

echo "Letting the demo activity age ${WARMUP}s ..."
sleep "$WARMUP"

mkdir -p "$OUT"
( cd "$ROOT/ios" && xcodegen generate >/dev/null )
# No CODE_SIGNING_ALLOWED=NO here: an unsigned app cannot use the Keychain, even in the Simulator.
echo "Running the screenshot UI test ..."
TEST_RUNNER_GATEWAY_URL="$GATEWAY_URL" TEST_RUNNER_GATEWAY_TOKEN="$GATEWAY_TOKEN" TEST_RUNNER_SCREENSHOT_DIR="$OUT" \
  TEST_RUNNER_GATEWAY_ENROLL_CODE="$ENROLL_CODE" \
  xcodebuild test -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA \
    -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$WORK/dd" \
    -only-testing:"MobileDBAUITests/$UI_TEST" >"$WORK/test.log" 2>&1 \
  || { KEEP_WORK=1; grep -E "error:|failed|FAIL" "$WORK/test.log" | head -15; die "UI test failed (full log: $WORK/test.log)"; }

if [[ "$SHOW_AUDIT" == "1" && -n "$STATE_DIR" && -f "$STATE_DIR/audit.jsonl" ]]; then
  echo "Gateway audit trail (key enrollment and kills):"
  "$PY" - "$STATE_DIR/audit.jsonl" <<'PYEOF'
import json, sys
for line in open(sys.argv[1]):
    a = json.loads(line)
    if a["action"] in ("key_enroll", "kill_challenge", "kill"):
        keep = {k: a[k] for k in ("action", "outcome", "user", "target", "session", "mode", "proof", "key", "reason") if k in a}
        print("  ", keep)
PYEOF
fi
echo "Done:"
ls -1 "$OUT"/*.png 2>/dev/null || true
