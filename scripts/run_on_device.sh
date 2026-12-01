#!/usr/bin/env bash
# Build MobileDBA, install it on your iPhone, and run the demo lab so the phone can try everything for real,
# including push notifications.
#
#   scripts/run_on_device.sh --team ABCDE12345 [--device NAME|UDID] [--no-push] [--require-proof] [--release] [--no-lab] [--dry-run]
#
# One-time setup you must do yourself is in the README ("Run on a real iPhone"): a paid Apple Developer account, Xcode signed
# in with your Apple ID, Developer Mode on the phone, and (for push) an APNs key. For push export:
#     APNS_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8   APNS_KEY_ID=XXXXXXXXXX      (APNS_TEAM_ID defaults to --team)
# Env overrides: DEVELOPER_DIR, BUNDLE_ID (default az.postgresql.mobiledba, must match project.yml).
#
# --no-push builds WITHOUT the push entitlement, which is what a free (Personal Team) Apple ID needs; everything but push works.
# --require-proof makes 'Demo primary' demand a Face ID-signed approval for kills, and prints a one-time enrollment code.
# --no-lab only builds, installs and launches the app: no demo lab is started and nothing is preloaded, so the app keeps its existing
# gateway settings and kill-approval enrollment (use it to ship a new build while a lab or a real gateway is already running).
# With --no-lab, set GATEWAY_URL and GATEWAY_TOKEN in the environment to launch a Debug build already pointed at that gateway (never
# as arguments: they would show up in the process list). Release builds ignore them (no debug hooks).
# --release builds the Release configuration (optimized, no debug hooks): the app cannot be preloaded with the gateway, so you
# type the URL and token (printed below) into its Settings once.
# The demo lab listens on all interfaces so the phone can reach it; Ctrl-C stops it and deletes everything.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUNDLE_ID="${BUNDLE_ID:-az.postgresql.mobiledba}"
PY="$ROOT/backend/.venv/bin/python"
TEAM=""; DEVICE=""; PUSH=1; PROOF=0; RELEASE=0; NO_LAB=0; DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team) TEAM="${2:?--team needs a value}"; shift 2 ;;
    --device) DEVICE="${2:?--device needs a value}"; shift 2 ;;
    --no-push) PUSH=0; shift ;;
    --require-proof) PROOF=1; shift ;;
    --release) RELEASE=1; shift ;;
    --no-lab) NO_LAB=1; shift ;;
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
echo "Team      : $TEAM    Bundle ID: $BUNDLE_ID    Push: $([[ $PUSH -eq 1 ]] && echo "on (key $APNS_KEY_ID)" || echo "off (no push entitlement; works with a free Apple ID)")    Kill proof: $([[ $PROOF -eq 1 ]] && echo required || echo "not required")"
if [[ $DRY_RUN -eq 1 ]]; then echo "Dry run: nothing built, installed or started."; exit 0; fi

# ---- build, install ----------------------------------------------------------------------
"$ROOT/scripts/generate_project.sh" $([[ $PUSH -eq 0 ]] && echo --no-push)
CONFIG="$([[ $RELEASE -eq 1 ]] && echo Release || echo Debug)"
echo "Building for the phone ($CONFIG$([[ $PUSH -eq 1 && $RELEASE -eq 0 ]] && echo ": push uses the APNs sandbox")) ..."
xcodebuild -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA -configuration "$CONFIG" \
  -destination "id=$UDID" -derivedDataPath "$WORK/dd" -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" \
  build >"$WORK/build.log" 2>&1 || {
    grep -E "error:" "$WORK/build.log" | sort -u | head -8
    die "build failed (full log kept at $WORK/build.log). 'No Account for Team' -> sign in to Xcode > Settings > Accounts; 'bundle identifier is not available' -> change it in ios/project.yml and BUNDLE_ID"; }
APP="$WORK/dd/Build/Products/$CONFIG-iphoneos/MobileDBA.app"
[[ -d "$APP" ]] || die "built app not found at $APP"
echo "Installing ..."
xcrun devicectl device install app --device "$UDID" "$APP" >"$WORK/install.log" 2>&1 || { tail -8 "$WORK/install.log"; die "install failed"; }

if [[ $NO_LAB -eq 1 ]]; then
  if [[ -n "${GATEWAY_URL:-}" && -n "${GATEWAY_TOKEN:-}" ]]; then
    [[ $RELEASE -eq 0 ]] || echo "note: Release builds have no debug hooks, so GATEWAY_URL / GATEWAY_TOKEN are ignored; enter them in Settings."
    echo "Launching the app on $NAME preloaded with the gateway $GATEWAY_URL (no demo lab started) ..."
    export DEVICECTL_CHILD_MOBILE_DBA_BASE_URL="$GATEWAY_URL" DEVICECTL_CHILD_MOBILE_DBA_TOKEN="$GATEWAY_TOKEN"
    export DEVICECTL_CHILD_MOBILE_DBA_SKIP_PUSH="$([[ $PUSH -eq 0 ]] && echo 1 || echo 0)"
  else
    echo "Launching the app on $NAME (no demo lab started: it keeps its gateway settings and enrollment) ..."
  fi
  xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID" >"$WORK/launch.log" 2>&1 || {
    tail -6 "$WORK/launch.log"
    die "launch failed. If iOS says the developer is untrusted: Settings > General > VPN & Device Management > trust your Apple ID"; }
  echo "Done: the new build is on $NAME."
  exit 0
fi

# ---- demo lab -----------------------------------------------------------------------------
echo "Starting the demo lab ..."
LAB_ARGS=(--lan --ready-file "$WORK/ready.json"); [[ $PUSH -eq 1 ]] && LAB_ARGS+=(--push); [[ $PROOF -eq 1 ]] && LAB_ARGS+=(--require-proof)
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
     DEVICECTL_CHILD_MOBILE_DBA_SKIP_PUSH="$([[ $PUSH -eq 0 ]] && echo 1 || echo 0)" \
     xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID" >"$WORK/launch.log" 2>&1; then
  tail -6 "$WORK/launch.log"
  echo "Could not launch automatically. If iOS says the developer is untrusted: Settings > General > VPN & Device Management >"
  echo "trust your Apple ID, then open the app and enter in Settings:  URL $URL   token $TOKEN"
fi
if [[ $RELEASE -eq 1 ]]; then
  echo "Release build: no debug hooks, so in the app open Settings (the gear) and enter:"
  echo "  Gateway URL: $URL"
  echo "  Token      : $TOKEN"
fi
echo
echo "The demo lab is running (it printed the URL and token above). Ctrl-C here stops it and deletes everything."
wait "$DEMO_PID" || true
