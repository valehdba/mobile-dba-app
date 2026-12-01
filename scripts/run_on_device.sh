#!/usr/bin/env bash
# Build MobileDBA, install it on your iPhone, and run the demo lab so the phone can try everything for real,
# including push notifications.
#
#   scripts/run_on_device.sh --team ABCDE12345 [--device NAME|UDID] [--no-push] [--dry-run]
#
# One-time setup you must do yourself is in the README ("Run on a real iPhone"): a paid Apple Developer account, Xcode signed
# in with your Apple ID, Developer Mode on the phone, and (for push) an APNs key. For push export:
#     APNS_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8   APNS_KEY_ID=XXXXXXXXXX      (APNS_TEAM_ID defaults to --team)
# Env overrides: DEVELOPER_DIR, BUNDLE_ID (default az.postgresql.mobiledba, must match project.yml).
#
# The demo lab listens on all interfaces so the phone can reach it; Ctrl-C stops it and deletes everything.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUNDLE_ID="${BUNDLE_ID:-az.postgresql.mobiledba}"
PY="$ROOT/backend/.venv/bin/python"
TEAM=""; DEVICE=""; PUSH=1; DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team) TEAM="${2:?--team needs a value}"; shift 2 ;;
    --device) DEVICE="${2:?--device needs a value}"; shift 2 ;;
    --no-push) PUSH=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
die() { echo "error: $*" >&2; exit 2; }

[[ -n "$TEAM" ]] || die "pass your 10-character Apple Developer Team ID: --team ABCDE12345 (developer.apple.com > Membership)"
command -v xcodegen >/dev/null || die "XcodeGen not found (brew install xcodegen)"
[[ -x "$PY" ]] || die "backend/.venv missing (python3.12 -m venv backend/.venv && backend/.venv/bin/pip install -r backend/requirements.txt)"
xcodebuild -version >/dev/null 2>&1 || die "Xcode not usable (DEVELOPER_DIR=$DEVELOPER_DIR)"

if [[ $PUSH -eq 1 ]]; then
  : "${APNS_KEY_PATH:?set APNS_KEY_PATH to your AuthKey_XXXXXXXXXX.p8 (or pass --no-push to skip push)}"
  : "${APNS_KEY_ID:?set APNS_KEY_ID to the 10-character key ID (or pass --no-push)}"
  [[ -f "$APNS_KEY_PATH" ]] || die "APNS_KEY_PATH is not a file: $APNS_KEY_PATH"
  export APNS_TEAM_ID="${APNS_TEAM_ID:-$TEAM}" APNS_TOPIC="$BUNDLE_ID"
fi

# ---- pick the phone ----------------------------------------------------------------------
WORK="$(mktemp -d -t mobile-dba-device)"
DEMO_PID=""
cleanup() {
  set +e
  [[ -n "$DEMO_PID" ]] && kill -INT "$DEMO_PID" 2>/dev/null && wait "$DEMO_PID" 2>/dev/null
  [[ "$WORK" == */mobile-dba-device* ]] && rm -rf "$WORK"   # only ever delete the directory we created
}
trap cleanup EXIT

xcrun devicectl list devices --json-output "$WORK/devices.json" >/dev/null 2>&1 || die "devicectl could not list devices"
read -r UDID NAME STATE < <("$PY" - "$WORK/devices.json" "$DEVICE" <<'PYEOF'
import json, sys
path, want = sys.argv[1], sys.argv[2]
devs = []
for d in json.load(open(path))["result"]["devices"]:
    hp, dp = d.get("hardwareProperties", {}), d.get("deviceProperties", {})
    if hp.get("reality") != "physical" or hp.get("platform") != "iOS":
        continue
    devs.append((hp.get("udid") or d["identifier"], dp.get("name", "?").replace(" ", "_"),
                 dp.get("developerModeStatus", "unknown"), d["identifier"]))
if want:
    devs = [x for x in devs if want in (x[0], x[1].replace("_", " "), x[3])]
if len(devs) != 1:
    sys.exit(f"{len(devs)} matching iPhones" + (": " + ", ".join(x[1] for x in devs) if devs else ""))
print(devs[0][0], devs[0][1], devs[0][2])
PYEOF
) || die "could not pick exactly one connected iPhone: connect and unlock it, tap Trust, or pass --device (see: xcrun devicectl list devices)"
NAME="${NAME//_/ }"
echo "iPhone    : $NAME ($UDID), Developer Mode: $STATE"
[[ "$STATE" == "enabled" ]] || die "Developer Mode is '$STATE' on $NAME. Turn it on: Settings > Privacy & Security > Developer Mode, then restart the phone. (If the switch is missing, connect it to this Mac and open Xcode > Window > Devices and Simulators once.)"
echo "Team      : $TEAM    Bundle ID: $BUNDLE_ID    Push: $([[ $PUSH -eq 1 ]] && echo "on (key $APNS_KEY_ID)" || echo off)"
if [[ $DRY_RUN -eq 1 ]]; then echo "Dry run: nothing built, installed or started."; exit 0; fi

# ---- build, install ----------------------------------------------------------------------
( cd "$ROOT/ios" && xcodegen generate >/dev/null )
echo "Building for the phone (Debug: push uses the APNs sandbox) ..."
xcodebuild -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA -configuration Debug \
  -destination "id=$UDID" -derivedDataPath "$WORK/dd" -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" \
  build >"$WORK/build.log" 2>&1 || {
    grep -E "error:" "$WORK/build.log" | sort -u | head -8
    die "build failed (full log kept at $WORK/build.log). 'No Account for Team' -> sign in to Xcode > Settings > Accounts; 'bundle identifier is not available' -> change it in ios/project.yml and BUNDLE_ID"; }
APP="$WORK/dd/Build/Products/Debug-iphoneos/MobileDBA.app"
[[ -d "$APP" ]] || die "built app not found at $APP"
echo "Installing ..."
xcrun devicectl device install app --device "$UDID" "$APP" >"$WORK/install.log" 2>&1 || { tail -8 "$WORK/install.log"; die "install failed"; }

# ---- demo lab -----------------------------------------------------------------------------
echo "Starting the demo lab ..."
LAB_ARGS=(--lan --ready-file "$WORK/ready.json"); [[ $PUSH -eq 1 ]] && LAB_ARGS+=(--push)
"$PY" "$ROOT/backend/scripts/demo_lab.py" "${LAB_ARGS[@]}" &
DEMO_PID=$!
for _ in $(seq 1 120); do
  [[ -s "$WORK/ready.json" ]] && break
  kill -0 "$DEMO_PID" 2>/dev/null || die "demo lab exited early"
  sleep 1
done
[[ -s "$WORK/ready.json" ]] || die "demo lab did not become ready"
URL="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1]))['url'])" "$WORK/ready.json")"
TOKEN="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1]))['token'])" "$WORK/ready.json")"

# ---- launch the app preloaded with the gateway (debug-build hook; DEVICECTL_CHILD_ vars reach the app) --------
echo "Launching the app on $NAME (unlock the phone; first run: trust the developer and allow Local Network + Notifications) ..."
if ! DEVICECTL_CHILD_MOBILE_DBA_BASE_URL="$URL" DEVICECTL_CHILD_MOBILE_DBA_TOKEN="$TOKEN" \
     xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID" >"$WORK/launch.log" 2>&1; then
  tail -6 "$WORK/launch.log"
  echo "Could not launch automatically. If iOS says the developer is untrusted: Settings > General > VPN & Device Management >"
  echo "trust your Apple ID, then open the app and enter in Settings:  URL $URL   token $TOKEN"
fi
echo
echo "The demo lab is running (it printed the URL and token above). Ctrl-C here stops it and deletes everything."
wait "$DEMO_PID" || true
