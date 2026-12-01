#!/usr/bin/env bash
# End-to-end test of direct database access (no gateway), through the real app UI in the Simulator, against REAL databases.
#
#   scripts/direct_e2e.sh [--dry-run]
#
# Give it the databases to test through the environment (never arguments). Either or both:
#   PostgreSQL 14+:  DIRECT_PG_HOST DIRECT_PG_PORT DIRECT_PG_DB DIRECT_PG_USER DIRECT_PG_PASSWORD
#                    (pg_stat_statements preloaded + installed for the Top SQL check; the role must be able to terminate backends)
#   Oracle:          DIRECT_ORA_HOST DIRECT_ORA_PORT DIRECT_ORA_SERVICE DIRECT_ORA_USER DIRECT_ORA_PASSWORD
#                    (SELECT on v_$session/v_$sql/v_$sqlstats/v_$sqlarea/v_$parameter, EXECUTE on dbms_lock, ALTER SYSTEM)
# Use TEST databases: it holds a lock pile-up on each (advisory locks / DBMS_LOCK, no tables) and TERMINATES one session it created.
# For each engine it starts backend/scripts/hold_pileup.py, boots a fresh Simulator, runs MobileDBAUITests/DirectAccessTests
# (add the database in Settings, test connection, lock tree, Top SQL, wait events, kill off by default, kill on, terminate),
# then stops the pile-ups and deletes the Simulator. Screenshots land in $OUT_DIR (default: a temp dir, printed at the end).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
PY="$ROOT/backend/.venv/bin/python"
DRY_RUN=0; [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
die() { echo "error: $*" >&2; exit 2; }

HAVE_PG=0; HAVE_ORA=0
[[ -n "${DIRECT_PG_HOST:-}" ]] && HAVE_PG=1
[[ -n "${DIRECT_ORA_HOST:-}" ]] && HAVE_ORA=1
[[ $((HAVE_PG + HAVE_ORA)) -gt 0 ]] || die "set DIRECT_PG_* and/or DIRECT_ORA_* (see the header of this script)"
if [[ $HAVE_PG -eq 1 ]]; then for v in DIRECT_PG_PORT DIRECT_PG_DB DIRECT_PG_USER DIRECT_PG_PASSWORD; do [[ -n "${!v:-}" ]] || die "$v is not set"; done; fi
if [[ $HAVE_ORA -eq 1 ]]; then for v in DIRECT_ORA_PORT DIRECT_ORA_SERVICE DIRECT_ORA_USER DIRECT_ORA_PASSWORD; do [[ -n "${!v:-}" ]] || die "$v is not set"; done; fi
[[ -x "$PY" ]] || die "backend/.venv missing"
command -v xcodegen >/dev/null || die "XcodeGen not found"

read -r RUNTIME TYPE_ID < <("$PY" - <<'PYEOF'
import json, subprocess, sys
j = lambda *a: json.loads(subprocess.run(["xcrun", "simctl", "list", *a, "-j"], capture_output=True, text=True, check=True).stdout)
rts = [r for r in j("runtimes")["runtimes"] if r.get("isAvailable") and "SimRuntime.iOS" in r["identifier"]]
tys = [t for t in j("devicetypes")["devicetypes"] if t["name"] == "iPhone 17 Pro"]
if not rts or not tys: sys.exit("no iOS Simulator runtime / iPhone 17 Pro")
print(sorted(rts, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]["identifier"], tys[0]["identifier"])
PYEOF
) || die "no usable Simulator"
echo "Engines: $([[ $HAVE_PG -eq 1 ]] && echo -n "PostgreSQL ")$([[ $HAVE_ORA -eq 1 ]] && echo -n "Oracle")"
echo "Plan: hold a lock pile-up on each, run the UI test on a fresh Simulator, TERMINATE one session per engine, clean up."
[[ $DRY_RUN -eq 1 ]] && { echo "Dry run: nothing started."; exit 0; }

WORK="$(mktemp -d -t mobile-dba-direct)"
OUT="${OUT_DIR:-$WORK/shots}"; mkdir -p "$OUT"
UDID=""; HOLD_PG_PID=""; HOLD_ORA_PID=""; KEEP=0
cleanup() {
  set +e
  [[ -n "$HOLD_PG_PID" ]] && kill -TERM "$HOLD_PG_PID" 2>/dev/null && wait "$HOLD_PG_PID" 2>/dev/null
  [[ -n "$HOLD_ORA_PID" ]] && kill -TERM "$HOLD_ORA_PID" 2>/dev/null && wait "$HOLD_ORA_PID" 2>/dev/null
  if [[ -n "$UDID" ]]; then xcrun simctl shutdown "$UDID" 2>/dev/null; xcrun simctl delete "$UDID" 2>/dev/null; fi
  if [[ $KEEP -eq 1 ]]; then echo "Logs kept: $WORK" >&2; elif [[ "$WORK" == */mobile-dba-direct* && "$OUT" != "$WORK/shots" ]]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

hold() {  # engine logfile -> pid on stdout
  ( cd "$ROOT/backend/scripts" && exec "$PY" hold_pileup.py "$1" ) >"$2" 2>&1 &
  echo $!
}
wait_ready() {  # logfile -> prints the READY line
  for _ in $(seq 1 60); do grep -q "^READY" "$1" 2>/dev/null && { grep "^READY" "$1"; return 0; }; sleep 1; done
  KEEP=1; cat "$1" >&2; die "pile-up did not become ready"
}
leaf_of() { sed -E 's/.*S4=([^ ]+).*/\1/' <<<"$1"; }

UDID="$(xcrun simctl create "MobileDBA Direct E2E" "$TYPE_ID" "$RUNTIME")"
xcrun simctl boot "$UDID"; xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl ui "$UDID" appearance "${APPEARANCE:-dark}"   # README screenshots are dark; APPEARANCE=light for light
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularMode active --cellularBars 4 --wifiBars 3 >/dev/null
"$ROOT/scripts/generate_project.sh" >/dev/null
echo "Building ..."
xcodebuild build-for-testing -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath "$WORK/dd" >"$WORK/build.log" 2>&1 || { KEEP=1; grep -E "error:" "$WORK/build.log" | head -10; die "build failed (log: $WORK/build.log)"; }

# One engine at a time, each pile-up started right before its own test: the pile-up sessions carry a 120 s lock_timeout, which a
# long build (or an earlier engine's test) would otherwise eat.
run_engine() {  # PG|ORA
  local test env_vars=() line
  if [[ "$1" == PG ]]; then
    test=testPostgresDirectEndToEnd
    HOLD_PG_PID="$(PGHOST="$DIRECT_PG_HOST" PGPORT="$DIRECT_PG_PORT" PGDATABASE="$DIRECT_PG_DB" PGUSER="$DIRECT_PG_USER" PGPASSWORD="$DIRECT_PG_PASSWORD" hold pg "$WORK/hold-pg.log")"
    line="$(wait_ready "$WORK/hold-pg.log")"; echo "PostgreSQL pile-up: $line"
    env_vars=(TEST_RUNNER_DIRECT_PG_HOST="$DIRECT_PG_HOST" TEST_RUNNER_DIRECT_PG_PORT="$DIRECT_PG_PORT" TEST_RUNNER_DIRECT_PG_DB="$DIRECT_PG_DB"
              TEST_RUNNER_DIRECT_PG_USER="$DIRECT_PG_USER" TEST_RUNNER_DIRECT_PG_PASSWORD="$DIRECT_PG_PASSWORD" TEST_RUNNER_HOLD_PG_LEAF="$(leaf_of "$line")")
  else
    test=testOracleDirectEndToEnd
    HOLD_ORA_PID="$(ORACLE_DSN="$DIRECT_ORA_HOST:$DIRECT_ORA_PORT/$DIRECT_ORA_SERVICE" ORACLE_USER="$DIRECT_ORA_USER" ORACLE_PASSWORD="$DIRECT_ORA_PASSWORD" hold oracle "$WORK/hold-ora.log")"
    line="$(wait_ready "$WORK/hold-ora.log")"; echo "Oracle pile-up: $line"
    env_vars=(TEST_RUNNER_DIRECT_ORA_HOST="$DIRECT_ORA_HOST" TEST_RUNNER_DIRECT_ORA_PORT="$DIRECT_ORA_PORT" TEST_RUNNER_DIRECT_ORA_SERVICE="$DIRECT_ORA_SERVICE"
              TEST_RUNNER_DIRECT_ORA_USER="$DIRECT_ORA_USER" TEST_RUNNER_DIRECT_ORA_PASSWORD="$DIRECT_ORA_PASSWORD" TEST_RUNNER_HOLD_ORA_LEAF="$(leaf_of "$line")")
  fi
  echo "Running $test ..."
  env "${env_vars[@]}" TEST_RUNNER_SCREENSHOT_DIR="$OUT" \
    xcodebuild test-without-building -project "$ROOT/ios/MobileDBA.xcodeproj" -scheme MobileDBA -destination "platform=iOS Simulator,id=$UDID" \
      -derivedDataPath "$WORK/dd" -only-testing:"MobileDBAUITests/DirectAccessTests/$test" >"$WORK/test-$1.log" 2>&1 \
    || { KEEP=1; grep -E "error:|failed|FAIL" "$WORK/test-$1.log" | head -15; die "UI test failed (log: $WORK/test-$1.log, screenshots: $OUT)"; }
  grep -E "Test Case .* (passed|failed|skipped)" "$WORK/test-$1.log" | sed 's/^.*DirectAccessTests\./  /' | sort -u
  if [[ "$1" == PG ]]; then kill -TERM "$HOLD_PG_PID" 2>/dev/null || true; wait "$HOLD_PG_PID" 2>/dev/null || true; HOLD_PG_PID=""
  else kill -TERM "$HOLD_ORA_PID" 2>/dev/null || true; wait "$HOLD_ORA_PID" 2>/dev/null || true; HOLD_ORA_PID=""; fi
}
[[ $HAVE_PG -eq 1 ]] && run_engine PG
[[ $HAVE_ORA -eq 1 ]] && run_engine ORA
echo "Screenshots: $OUT"
