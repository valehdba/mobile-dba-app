#!/usr/bin/env bash
# Build MobileDBA, install it on your iPhone and launch it.
#
#   scripts/run_on_device.sh --team ABCDE12345 [--device NAME|UDID] [--release] [--widget] [--dry-run]
#
# The app alone can be signed by a free "Personal Team" Apple ID. --widget adds the home-screen widget, which needs the App Group
# capability: a paid Apple Developer team registers it by itself; a free team is refused (README, Home-screen widget). One-time setup you do
# yourself (README, "Run on a real iPhone"): Xcode signed in with your Apple ID, Developer Mode on the phone, the phone
# connected and unlocked. Your saved databases stay on the phone across reinstalls.
# --release builds the Release configuration (optimized, no debug hooks); the default is Debug.
# Env overrides: DEVELOPER_DIR, BUNDLE_ID (default az.postgresql.mobiledba, must match project.yml).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUNDLE_ID="${BUNDLE_ID:-az.postgresql.mobiledba}"
PY="$ROOT/backend/.venv/bin/python"
TEAM=""; DEVICE=""; RELEASE=0; DRY_RUN=0; WIDGET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team) TEAM="${2:?--team needs a value}"; shift 2 ;;
    --device) DEVICE="${2:?--device needs a value}"; shift 2 ;;
    --release) RELEASE=1; shift ;;
    --widget) WIDGET=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
die() { echo "error: $*" >&2; exit 2; }

[[ -n "$TEAM" ]] || die "pass your 10-character Apple Developer Team ID: --team ABCDE12345 (developer.apple.com > Membership, or Xcode > Settings > Accounts)"
command -v xcodegen >/dev/null || die "XcodeGen not found (brew install xcodegen)"
[[ -x "$PY" ]] || die "backend/.venv missing (python3.12 -m venv backend/.venv && backend/.venv/bin/pip install -r backend/requirements.txt)"
xcodebuild -version >/dev/null 2>&1 || die "Xcode not usable (DEVELOPER_DIR=$DEVELOPER_DIR)"

# ---- pick the phone ----------------------------------------------------------------------
WORK="$(mktemp -d -t mobile-dba-device)"
cleanup() { set +e; [[ "$WORK" == */mobile-dba-device* ]] && rm -rf "$WORK"; }   # only ever delete the directory we created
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
echo "Team      : $TEAM    Bundle ID: $BUNDLE_ID"
if [[ $DRY_RUN -eq 1 ]]; then echo "Dry run: nothing built or installed."; exit 0; fi

# ---- build, install, launch --------------------------------------------------------------
"$ROOT/scripts/generate_project.sh" $([[ $WIDGET -eq 1 ]] || echo --no-widget)
CONFIG="$([[ $RELEASE -eq 1 ]] && echo Release || echo Debug)"
echo "Building for the phone ($CONFIG) ..."
xcodebuild -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA -configuration "$CONFIG" \
  -destination "id=$UDID" -derivedDataPath "$WORK/dd" -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" \
  build >"$WORK/build.log" 2>&1 || {
    grep -E "error:" "$WORK/build.log" | sort -u | head -8
    die "build failed. 'No Account for Team' -> sign in to Xcode > Settings > Accounts; 'bundle identifier is not available' -> change it in ios/project.yml and BUNDLE_ID"; }
APP="$WORK/dd/Build/Products/$CONFIG-iphoneos/MobileDBA.app"
[[ -d "$APP" ]] || die "built app not found at $APP"
echo "Installing ..."
xcrun devicectl device install app --device "$UDID" "$APP" >"$WORK/install.log" 2>&1 || { tail -8 "$WORK/install.log"; die "install failed"; }
echo "Launching the app on $NAME (first run: trust the developer, and allow Local Network if the database is on your LAN) ..."
xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID" >"$WORK/launch.log" 2>&1 || {
  tail -6 "$WORK/launch.log"
  die "launch failed. If iOS says the developer is untrusted: Settings > General > VPN & Device Management > trust your Apple ID"; }
echo "Done: the new build is on $NAME."
