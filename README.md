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

## Roadmap

1. Push alerts for blocking chains / long queries (poller + APNs)
2. Lock tree view, wait-event summary, replication lag, top SQL
3. Face ID gate before kill; per-user tokens and audit log
4. Oracle RAC (`gv$session`), PG `pg_stat_statements`
