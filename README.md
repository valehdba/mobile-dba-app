# mobile-dba

iPhone app for on-call DBA tasks on **PostgreSQL** and **Oracle**: list sessions, find long-running
queries, find blocking chains, and (optionally) cancel/terminate a session.

## Architecture

```mermaid
flowchart LR
    A[iPhone app<br/>SwiftUI] -- HTTPS + bearer token --> G[Gateway<br/>FastAPI]
    G -- psycopg --> P[(PostgreSQL<br/>pg_stat_activity)]
    G -- python-oracledb thin --> O[(Oracle<br/>v$session)]
```

The phone never talks to a database directly: no DB credentials on the device, no DB ports exposed.
Run the gateway next to the databases and reach it over VPN or a TLS reverse proxy.

## Safety model

- Read-only by default. `allow_kill: true` must be set per target in `targets.yaml`.
- Kill endpoint defaults to `dry_run: true`; the app only sends `dry_run: false` after an explicit confirmation dialog.
- Cancel/terminate in the app needs confirmation **and** Face ID (device passcode as fallback), asked fresh every time.
  It fails closed: a device with no passcode/biometrics cannot kill. This is a client-side gate against a lost or
  borrowed unlocked phone; the gateway still trusts the bearer token (per-user tokens are on the roadmap).
- DB passwords come from environment variables, never from files in git. The app token lives in the iOS Keychain.
- Use a dedicated low-privilege DB role. PostgreSQL: `pg_monitor` (+ `pg_signal_backend` for kill).
  Oracle: `SELECT` on `v_$session`, `v_$sql` (+ `ALTER SYSTEM` for kill).
- Rollback: a killed session cannot be restored. To revoke kill ability, set `allow_kill: false` and restart the gateway,
  or revoke the DB privilege.

## Run the gateway

```bash
cd backend
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
cp targets.example.yaml targets.yaml        # edit
export MOBILE_DBA_API_TOKEN="$(openssl rand -hex 24)"
export PG_PROD_1_PASSWORD=...               # one env var per target
.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8080
.venv/bin/python -m pytest
```

## Alerts (push)

The gateway polls each target that sets `alert_blocking_seconds` in `targets.yaml`, groups blocked sessions by the
root blocker of their chain, and sends **one push per chain** via APNs. It alerts again only after the chain has
cleared and recurs. Push text contains the target name, session id/user and wait time, never SQL text.

**Long-running alerts** use `alert_long_running_seconds`: any *unblocked* session that is `active` or
`idle in transaction` for at least that long. Blocked sessions are left to the blocking alert. Each session alerts once
per occurrence, and several sessions crossing the threshold in the same poll are batched into one push per target.
Both thresholds are optional and independent per target.

Setup (needs a paid Apple Developer account):

1. Apple Developer → Keys → create a key with **Apple Push Notifications service**; download the `.p8`.
2. Export on the gateway host:

```bash
export APNS_KEY_PATH=/secure/path/AuthKey_XXXXXXXXXX.p8
export APNS_KEY_ID=XXXXXXXXXX
export APNS_TEAM_ID=YYYYYYYYYY
export APNS_TOPIC=az.postgresql.mobiledba      # the app bundle id
export MOBILE_DBA_STATE_DIR=/var/lib/mobile-dba  # devices.json (device tokens, mode 0600)
export MOBILE_DBA_POLL_SECONDS=30
```

3. Run the app on a real device (push does not work in the Simulator for APNs tokens), allow notifications,
   and it registers itself via `PUT /api/devices`. Debug builds use the APNs sandbox, release builds production.

If `alert_blocking_seconds` is set but the `APNS_*` variables are missing, the gateway logs a warning and runs without alerts.

## Build the app

Requires full Xcode (15+). Then:

```bash
brew install xcodegen
cd ios && xcodegen generate && open MobileDBA.xcodeproj
```

## API

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/targets` | configured databases |
| GET | `/api/targets/{id}/sessions?state=&user=&min_seconds=` | all client sessions |
| GET | `/api/targets/{id}/long-running?min_seconds=60` | active / idle-in-transaction over threshold |
| GET | `/api/targets/{id}/blocking` | blockers and blocked sessions |
| POST | `/api/targets/{id}/sessions/{sid}/kill` | `{mode, confirm, dry_run}` |
| PUT | `/api/devices` | register APNs device token `{token, sandbox}` |
| DELETE | `/api/devices/{token}` | unregister a device |

## Roadmap

1. Lock tree view, wait-event summary, replication lag, top SQL
2. Per-user tokens and audit log; server-side enforcement of the kill approval
3. Oracle RAC (`gv$session`), PG `pg_stat_statements`
