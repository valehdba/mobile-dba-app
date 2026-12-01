# mobile-dba

iPhone app for on-call DBA tasks on **PostgreSQL** and **Oracle**: list sessions, find long-running
queries, find blocking chains, and (optionally) cancel/terminate a session.

## Screenshots

**Gateway mode** (first ten) and **direct mode** (last eight), in dark theme.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/01-databases.png" width="230"><br><sub><b>Databases</b><br>what your account may do on each</sub></td>
    <td align="center"><img src="docs/screenshots/02-long-running.png" width="230"><br><sub><b>Long-running</b><br>active and idle-in-transaction</sub></td>
    <td align="center"><img src="docs/screenshots/03-blocking.png" width="230"><br><sub><b>Blocking</b><br>blockers first, then who they hold up</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/04-lock-tree.png" width="230"><br><sub><b>Lock tree</b><br>root blocker and who waits on whom</sub></td>
    <td align="center"><img src="docs/screenshots/05-session-detail.png" width="230"><br><sub><b>Session detail</b><br>the exact SQL to read and copy, dry run, Face ID-approved cancel/terminate</sub></td>
    <td align="center"><img src="docs/screenshots/06-kill-confirm.png" width="230"><br><sub><b>Kill confirmation</b><br>the statement is shown again; nothing runs until you confirm</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/07-wait-events.png" width="230"><br><sub><b>Wait events</b><br>average active sessions by wait type</sub></td>
    <td align="center"><img src="docs/screenshots/08-replication.png" width="230"><br><sub><b>Replication</b><br>standbys, slots, and expected standbys that are missing</sub></td>
    <td align="center"><img src="docs/screenshots/09-top-sql.png" width="230"><br><sub><b>Top SQL</b><br>costliest statements, ranked by total time, calls, spills ...</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/10-statement-detail.png" width="230"><br><sub><b>Statement detail</b><br>cost, rows, I/O, and Copy query</sub></td>
    <td align="center"><img src="docs/screenshots/11-direct-empty.png" width="230"><br><sub><b>No gateway needed</b><br>first launch: add a database yourself</sub></td>
    <td align="center"><img src="docs/screenshots/12-direct-add-database.png" width="230"><br><sub><b>Add a database</b><br>type, host, port, name, user, password</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/13-direct-test-connection.png" width="230"><br><sub><b>Test connection</b><br>login and privilege check before saving</sub></td>
    <td align="center"><img src="docs/screenshots/14-direct-settings.png" width="230"><br><sub><b>Settings</b><br>databases kept on the phone; gateway is optional</sub></td>
    <td align="center"><img src="docs/screenshots/15-direct-postgresql-lock-tree.png" width="230"><br><sub><b>Direct: PostgreSQL</b><br>live lock tree, straight from the phone</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/16-direct-postgresql-top-sql.png" width="230"><br><sub><b>Direct: PostgreSQL</b><br>Top SQL from pg_stat_statements</sub></td>
    <td align="center"><img src="docs/screenshots/17-direct-oracle-lock-tree.png" width="230"><br><sub><b>Direct: Oracle</b><br>live lock tree from v$session</sub></td>
    <td align="center"><img src="docs/screenshots/18-direct-oracle-top-sql.png" width="230"><br><sub><b>Direct: Oracle</b><br>Top SQL from v$sqlstats</sub></td>
  </tr>
</table>

Captured from the real app in the iOS Simulator (iPhone 17 Pro, iOS 27.2), dark appearance. The first ten run against the
[demo lab](#try-it-locally-no-real-database-needed) (synthetic data): `scripts/take_screenshots.sh`. The direct-mode ones come from
`scripts/direct_e2e.sh` against a local PostgreSQL and Oracle. Both take `APPEARANCE=light` for light screenshots.

## Two ways to connect

**Direct (no gateway).** In the app: Settings > Databases > Add database. Pick PostgreSQL or Oracle, then enter host/IP, port,
database name (or Oracle service name / SID), user and password. Tap **Test connection** to check the login and which
privileges the account has, then Save. The phone connects straight to the database (PostgresNIO / OracleNIO); nothing sits in between.

**Gateway (optional).** Settings > Gateway: URL and personal token. This adds what a server can do and a phone cannot:
push alerts, an audit log, and kill approval enforced by the server.

```mermaid
flowchart LR
    A[iPhone app<br/>SwiftUI] -- direct: PostgresNIO / OracleNIO --> P[(PostgreSQL)]
    A -- direct --> O[(Oracle)]
    A -. optional: HTTPS + bearer token .-> G[Gateway<br/>FastAPI]
    G --> P
    G --> O
```

| | Direct | Gateway |
|---|---|---|
| Sessions, long-running, blocking, lock tree, wait events, replication, Top SQL | yes (same logic, ported to Swift) | yes |
| Cancel / terminate | off by default per database; Face ID **on the phone** before it runs | per-user role, audit log, optional server-enforced Face ID proof |
| Push alerts, audit log | no (needs a server) | yes |
| DB credentials | in this iPhone's Keychain (this device only, never in UserDefaults or the repo) | not on the phone |
| Network | the database must be reachable from the phone (same network or VPN) | only the gateway must be |

**Oracle login role.** The add-database form has **Connect as: Normal / SYSDBA / SYSOPER** for Oracle. `SYS` can only log in as
SYSDBA (or SYSOPER); with Normal the app explains ORA-28009 and says to change "Connect as". SYSDBA is full administrative
access: prefer a dedicated monitoring user, and keep **Allow cancel / terminate** off unless you need it.

Direct-mode advice: use a dedicated monitoring role (`pg_monitor`, plus `pg_signal_backend` only if you turn kill on; on Oracle
`SELECT` on `v$session`, `v$sqlstats`, `v$sqlarea`, plus `ALTER SYSTEM` only for kill), and use TLS where the server has it.
The Swift port of the analysis code is checked against the Python original: `backend/scripts/make_swift_fixtures.py` runs the real
Python functions on seeded random inputs into `ios/MobileDBATests/Fixtures/analysis_cases.json`, and `AnalysisEquivalenceTests`
compares the Swift output. Regenerate the fixtures after changing `base.py`, `waits.py` or `replication.py`.
OracleNIO is pinned to a release candidate (`1.0.0-rc.4`) in `ios/project.yml`.

### Test direct mode end to end

```bash
# any reachable PostgreSQL 14+ and/or Oracle; the script holds a real lock pile-up, drives the app on a fresh Simulator
# (add the database, test, lock tree, top SQL, wait events, enable kill, terminate), then cleans up
DIRECT_PG_HOST=127.0.0.1 DIRECT_PG_PORT=5432 DIRECT_PG_DB=postgres DIRECT_PG_USER=... DIRECT_PG_PASSWORD=... \
DIRECT_ORA_HOST=... DIRECT_ORA_PORT=1521 DIRECT_ORA_SERVICE=FREEPDB1 DIRECT_ORA_USER=... DIRECT_ORA_PASSWORD=... \
  scripts/direct_e2e.sh            # --dry-run prints the plan
```

`backend/scripts/hold_pileup.py pg|oracle` is the pile-up holder it uses (also handy by hand).

## Architecture (gateway mode)

```mermaid
flowchart LR
    A[iPhone app<br/>SwiftUI] -- HTTPS + bearer token --> G[Gateway<br/>FastAPI]
    G -- psycopg --> P[(PostgreSQL<br/>pg_stat_activity)]
    G -- python-oracledb thin --> O[(Oracle<br/>v$session)]
```

With a gateway the phone holds no DB credentials and no DB ports are exposed.
Run the gateway next to the databases and reach it over VPN or a TLS reverse proxy.

## Safety model

- Read-only by default. `allow_kill: true` must be set per target in `targets.yaml`, **and** the caller must be an `operator`.
- Per-user tokens (see below): only SHA-256 hashes are stored, roles are `viewer` / `operator`, and each user can be limited
  to specific targets. Revoking a user takes effect on their next request, no restart.
- Audit log: every kill outcome, device registration and failed login is appended to `audit.jsonl` (hash-chained, no SQL text).
- Kill endpoint defaults to `dry_run: true`; the app only sends `dry_run: false` after an explicit confirmation dialog.
- Cancel/terminate in the app needs confirmation **and** Face ID (device passcode as fallback), asked fresh every time, and it
  fails closed: a device with no passcode/biometrics cannot kill. On its own that is a client-side gate against a lost or
  borrowed unlocked phone. For a gate the **server** enforces, set `require_kill_proof: true` on a target (next section):
  then a real kill needs a signature from an enrolled phone's Secure Enclave key, which only signs after Face ID, so a leaked
  operator token by itself can no longer terminate anything.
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
export MOBILE_DBA_STATE_DIR=./state         # audit.jsonl and devices.json live here
.venv/bin/python -m app.users add valeh --role operator   # prints the user's token once
.venv/bin/python -m app.users add oncall1 --role viewer --targets pg-prod-1
export PG_PROD_1_PASSWORD=...               # one env var per target
.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8080   # keep a single worker (audit chain, device store)
.venv/bin/python -m pytest
```

## Kill approval proof (Face ID, enforced by the gateway)

Without this, Face ID is only a check inside the app, and anyone holding an operator's bearer token can call the kill API
directly. With `require_kill_proof: true` on a target, the gateway refuses every **real** kill unless an enrolled phone signed
that exact kill:

```yaml
- id: pg-prod-1
  allow_kill: true
  require_kill_proof: true      # dry runs still need no proof
```

1. **Enroll the phone (once).** The admin issues a one-time code on the gateway host:
   `python -m app.users enroll-code valeh --ttl 600`. In the app, Settings > Kill approval: enter the code and tap *Enroll this
   iPhone*. The phone creates a P-256 key **in its Secure Enclave** (never exportable, only usable after a Face ID match; adding a
   new face invalidates it, so re-enroll after that) and sends only the public key. Hand the code over out of band, not in the
   same message as the token: the token alone cannot enroll anything, and five wrong guesses lock enrollment for that user.
2. **Every real kill.** The app asks for a challenge (single use, 60 s, bound to the user, target, session and mode), signs it
   with the Secure Enclave key (**this is where Face ID appears**) and sends the signature with the kill. The gateway verifies it
   against the enrolled public key before doing anything. Replayed, expired, mismatched (another session, mode or user) and
   wrongly signed proofs are refused and audited; a challenge gets exactly one attempt.
3. **Audit.** `key_enroll`, `kill_challenge` and `kill` records carry `proof: verified` and the key id (never the signature or
   the nonce).
4. **Admin.** `python -m app.users keys [NAME]` lists enrolled phones; `revoke-key KEY_ID` takes one away at once (a lost phone);
   `revoke NAME` removes the user and their keys.

What it does and does not buy you: a stolen token (or a compromised app backend) can read, but cannot terminate anything without
the phone *and* a Face ID match. It does **not** protect against a compromised gateway host (which holds the audit log, the
enrolled public keys and the database credentials), and the gateway cannot verify that an enrolled key really sits in a Secure
Enclave (that needs Apple App Attest, on the roadmap); it trusts the admin-issued code for that. Challenges are kept in memory,
so run a single gateway worker. The Simulator has no Secure Enclave or Face ID: there the key is an ordinary Keychain key, which
exercises the whole protocol but nothing hardware-bound.

Verification: 27 unit and API tests (every way a proof can be wrong, enrollment abuse and lockout, the admin CLI);
`scripts/proof_crosscheck.sh` compiles the app's own `KeyCrypto.swift` for macOS and checks that Apple-signed messages verify on
the gateway (and that tampering and other keys do not); and `UI_TEST=KillProofTests DEMO_ARGS=--require-proof SHOW_AUDIT=1
WARMUP=5 scripts/take_screenshots.sh` runs enroll-then-terminate through the real app in the Simulator against a live gateway
and prints the audit trail. **Not verified:** the Secure Enclave key creation, the Face ID prompt, and the biometric binding on a
physical iPhone (they compile for a device build, but I could not run them).

## Users and audit

```bash
python -m app.users add NAME --role operator|viewer [--targets pg1,ora1]   # token printed once, hash stored
python -m app.users list
python -m app.users revoke NAME                                            # immediate
python -m app.audit verify state/audit.jsonl                               # detect edited/removed records
```

Each person gets their own token (enter it in the app's Settings). Push alerts go only to devices whose owner is still a
user and may see that target. Audited: `kill` (`dry_run`, `attempt`, `executed`, `failed`, `denied`, `not_found`),
`device_register` / `device_unregister`, and failed logins (source IP only, never the token). Routine reads are not logged.
The chain detects edits and mid-file deletions, not truncation of the tail; forward the log to syslog/SIEM if you need that.
The source IP is the direct peer address, so behind a reverse proxy it is the proxy's.

## Alerts (push)

The gateway polls each target that sets `alert_blocking_seconds` in `targets.yaml`, groups blocked sessions by the
root blocker of their chain, and sends **one push per chain** via APNs. It alerts again only after the chain has
cleared and recurs. Push text contains the target name, session id/user and wait time, never SQL text.

**Long-running alerts** use `alert_long_running_seconds`: any *unblocked* session that is `active` or
`idle in transaction` for at least that long. Blocked sessions are left to the blocking alert. Each session alerts once
per occurrence, and several sessions crossing the threshold in the same poll are batched into one push per target.
**Replication alerts** use `alert_replication: warning|critical` (PostgreSQL targets only; setting it on an Oracle target is a
config error). The poller evaluates the same severities as the replication view and pushes when a standby or a replication
slot first reaches that level, or escalates from warning to critical. A problem that persists does not repeat, and flapping
between warning and critical stays quiet; once it clears, a recurrence alerts again. Several new problems found in one poll
are batched into one push per target, titled with the worst severity, e.g. `Replication critical on PG prod` /
`slot lab_slot: slot is inactive; retains 2.1 GiB of WAL`. A failed poll (database unreachable) is not treated as a recovery.
Pushes name standbys and slots (infrastructure), never SQL.

**A standby that disappears** is caught by listing the standbys you expect on the target (the gateway cannot otherwise know
which should exist):

```yaml
- id: pg-prod-1
  expected_standbys: [replica-1, 10.0.0.12]   # application_name (cluster_name) or client address, case-insensitive
  standby_missing_polls: 2                    # consecutive polls it must be missing before a push (default 2)
```

A listed standby that is not in `pg_stat_replication` shows on the replication screen as a critical **missing standby** at once.
The push waits for `standby_missing_polls` polls in a row (about a minute at the default 30 s), so a reconnect blip pages
nobody; a failed poll counts as neither a miss nor a recovery. It alerts once, stays quiet while it is still gone and when it
returns, and alerts again if it disappears again. A missing standby is always critical, and `expected_standbys` alone is enough
to turn the alert on (`alert_replication` is then only needed for the warning-level lag and slot alerts). Name the standby by
setting `cluster_name` (or `application_name` in `primary_conninfo`) on it; otherwise it appears as `walreceiver`.
All three alert types are optional and independent per target.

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

## Integration test: real lock pile-up (PostgreSQL and Oracle)

`backend/scripts/pileup_test.py` (PostgreSQL) and `pileup_oracle_test.py` (Oracle) share their checks in `pileup_common.py`. The PostgreSQL one builds a real 3-level blocking chain on PostgreSQL 14+ and checks the lock tree against it:

```
S1 holds K1  ->  S2 (holds K2, waits K1) -> S3 (waits K2)
             \->  S4 (waits K1)
```

It uses session-level **advisory locks**, so it creates no tables and touches no data. Test sessions are tagged
`application_name='mobile-dba-pileup-<id>'`, use a random lock namespace, and have `lock_timeout` / `idle_session_timeout`
so they clean up on their own even if the script is killed. Rollback = close S1; nothing else to undo.

```bash
cd backend
export PGHOST=... PGPORT=5432 PGUSER=... PGDATABASE=postgres      # libpq env or ~/.pgpass: no password on the command line
.venv/bin/python scripts/pileup_test.py --dry-run                 # connect, show the plan, create nothing
.venv/bin/python scripts/pileup_test.py                           # asks to confirm (or pass --yes)

# also verify the gateway endpoint (it must watch the same server)
MOBILE_DBA_TOKEN=... .venv/bin/python scripts/pileup_test.py --gateway-url https://gw.example --target pg-prod-1

MOBILE_DBA_PILEUP=1 .venv/bin/python -m pytest tests/test_pileup_integration.py -s   # opt-in pytest wrapper
```

Exit codes: 0 pass, 1 a check failed, 2 setup/usage problem. Checks: tree shape, sizes, child order and `blocked_by`
(direct, and via the gateway if given), then that the tree is empty of test sessions once released.

**Oracle** builds the same chain with `DBMS_LOCK` user locks (numeric ids), so again no tables, no data, and nothing written
to `SYS.DBMS_LOCK_ALLOCATED`. Credentials come from environment variables, never arguments:

```bash
export ORACLE_USER=... ORACLE_PASSWORD=... ORACLE_DSN=host:1521/service_name
.venv/bin/python scripts/pileup_oracle_test.py --dry-run          # preflight: privileges, version, RAC note; creates nothing
.venv/bin/python scripts/pileup_oracle_test.py                    # or --yes; add --gateway-url/--target as above
MOBILE_DBA_PILEUP_ORACLE=1 .venv/bin/python -m pytest tests/test_pileup_oracle_integration.py -s
```

The test user needs `CREATE SESSION`, `SELECT` on `v_$session` / `v_$sql` (or `SELECT_CATALOG_ROLE`) and
`EXECUTE` on `sys.dbms_lock`; `--dry-run` reports whichever is missing. `ALTER SYSTEM` is optional and only used to clear
stragglers tagged with this run's `MODULE`. Waiters have a 120 s lock timeout, so nothing stays blocked if the script dies,
and closing S1 is the rollback. `v$session` is per instance: on RAC connect to one instance, not the SCAN listener
(the script aborts if the sessions land on different instances).

Without an Oracle server, `tests/test_oracle_rows.py` still covers the adapter's row mapping and the tree built from it.

## Replication lag (PostgreSQL)

`GET /api/targets/{id}/replication` works against a primary or a standby (the app shows it from the arrows icon in the
database toolbar). On a **primary** it lists each standby (`pg_stat_replication`: state, sync mode, lag in bytes and
seconds) and every replication slot with the WAL it retains (`pg_replication_slots`, including an inactive slot that
holds WAL, the classic disk-full outage). On a **standby** it reports the WAL receiver status, the replay backlog, replay
lag and whether replay is paused. "Caught up" (everything received is replayed) counts as zero lag even on an idle primary,
so a quiet system does not look broken. The role needs `pg_monitor` to see all `pg_stat_replication` columns.

Every item gets a severity from fixed thresholds in `app/db/replication.py`:

| | warning | critical |
|---|---|---|
| replay lag | >= 10 s or >= 100 MiB behind | >= 60 s or >= 1 GiB behind |
| standby | not streaming, receiver down, replay paused | |
| slot | inactive; WAL needed may be removed (`unreserved`) | retains >= 10 GiB, inactive and retains >= 1 GiB, or WAL lost |

`backend/scripts/replication_lab.py` proves it against real servers: it builds a throwaway primary and streaming standby
from local PostgreSQL 14+ binaries (temp dir, 127.0.0.1 only, random ports, trust auth, all deleted afterwards), pauses
replay while writing ~270 MB of WAL, resumes, then stops the standby to leave the slot inactive, and checks the gateway's
real SQL at each stage. The real alert poller runs against the primary throughout (only APNs is faked) and the lab asserts
exactly one push for the lag, silence on recovery, one for the inactive slot, one for the standby it is told to expect once
that standby is gone, silence when it returns, and a second push when it disappears again (27 checks; `--dry-run` shows the plan;
`--pg-bin DIR` or `PG_BIN` picks the binaries).

## Top SQL (PostgreSQL and Oracle)

`GET /api/targets/{id}/top-sql` ranks the costliest statements from `pg_stat_statements` (database toolbar, list icon).
Order by total time (where the time goes), average time, calls, rows, disk reads, temp-file spills or WAL. Each statement
shows its share of all recorded execution time, cache-hit rate, rows per call, and the detail screen has a **Copy query**
button for pasting into `psql` / `EXPLAIN`. Text is normalized (`WHERE id = $1`), and the statistics are cumulative since the
last reset, which the screen shows ("statistics since 3h 20m ago"), along with a warning when entries were evicted
(`pg_stat_statements.max` too low). The gateway never resets the statistics.

Prerequisites, and what the screen tells you when one is missing instead of failing:

```sql
-- postgresql.conf: shared_preload_libraries = 'pg_stat_statements'   (restart required)
CREATE EXTENSION pg_stat_statements;          -- in the database the gateway connects to
GRANT pg_read_all_stats TO mobile_dba_ro;     -- or pg_monitor: otherwise other users' queries read "<insufficient privilege>"
```

Monitoring queries (this gateway's own, exporters, anything touching `pg_stat_activity` / replication views) are hidden by
default so they do not drown the real workload (`include_monitoring=true` shows them). Query text is only ever returned to
authenticated users with access to that target; it is never put in push notifications. `queryid` is NULL for statements
the role is not allowed to see. Entries are per `(user, database, queryid)`, so the same text from two users appears twice.

**Oracle** shows the same screen from `v$sqlstats`, the cheap per-`sql_id` view whose statistics survive a cursor aging out
of `v$sql`. Orderings: total (elapsed) time, average, executions, rows, disk reads, logical reads (buffer gets) and CPU time.
Differences from PostgreSQL: no per-call slowest/std-deviation and no temp or WAL figures (those two orderings are a 422);
the query text is the first 1000 characters; the parsing schema comes from `v$sqlarea` and is looked up only for the rows
returned (never per candidate, which would be quadratic on a large shared pool); cache hit is the classic
`1 - disk_reads / buffer_gets`. By default recursive SQL parsed by dictionary schemas (`SYS`, `SYSTEM`, `DBSNMP`, ...) and
this gateway's own monitoring queries are hidden (`include_monitoring=true` shows them). It needs Oracle 12.1+ and
`GRANT SELECT ON sys.v_$sqlstats` and `sys.v_$sqlarea` (or `SELECT_CATALOG_ROLE`); without them the screen shows the grant to
run instead of failing. Single instance (`v$`, not `gv$`). One Oracle-specific thing to know: `ELAPSED_TIME` is *database
time*, so idle-class waits such as `DBMS_SESSION.SLEEP` are not counted (a 1 s sleep shows about 1 ms). That is Oracle's
semantics, not a gateway quirk, and the app's footer says so. The query is not free either: on a small test pool each call costs about 100 ms of database CPU (it
aggregates `v$sqlstats` and scans `v$sqlarea` once for the schema filter), more on a very large shared pool, and it is subject
to the gateway's 10 s call timeout. It is on demand only (nothing polls it), and it hides itself by default. **Verified against Oracle Free 23ai (23.26.4)** by
`scripts/oracle_top_sql_test.py` (below); other Oracle versions are untested.

`backend/scripts/top_sql_lab.py` verifies the PostgreSQL side on a real throwaway cluster (32 checks): the "not installed" and "not
preloaded" messages, a workload with known counts (400 lookups, 4 x 0.5 s sleeps, 600,000 rows, a spilling sort, updates)
against every ordering and filter, the percentages, the privilege warning before and after `GRANT pg_read_all_stats`, and
that an injection attempt through `order_by` or `database` is rejected or inert (`--dry-run` shows the plan).

## Testing against a real Oracle (Docker)

Three scripts exercise the Oracle code on a real database. **Use a test database**: they create sessions, and two of them
create or kill things (each only ever touches objects it created itself, and says so in its `--dry-run` plan). All read
credentials from the environment, never from arguments.

| Script | Proves | Touches |
|---|---|---|
| `backend/scripts/pileup_oracle_test.py` | the `v$session` SQL, `DBMS_LOCK` blocking and the lock tree, directly and through the gateway | 4 tagged sessions, no objects |
| `backend/scripts/oracle_top_sql_test.py` | Top SQL: every ordering, units, filters, parsing schema, the missing-grant message (a real ORA-00942), injection | one scratch table `LAB_TOPSQL_<id>` it drops again |
| `backend/scripts/oracle_gateway_e2e.py` | all Oracle endpoints through a real gateway, and **kill** (`ALTER SYSTEM KILL SESSION`) with its dry run, confirm, 404 and audit log | one victim session it creates itself |

A disposable Oracle Free server (the `slim-faststart` image is pre-initialized, so it is ready in seconds; about 6 GB on disk):

```bash
docker run -d --name mobile-dba-oracle -p 127.0.0.1:1521:1521 -e ORACLE_PASSWORD="$(openssl rand -base64 18)" gvenzl/oracle-free:slim-faststart
docker logs mobile-dba-oracle 2>&1 | grep "DATABASE IS READY TO USE"      # then connect to service FREEPDB1 as SYS (SYSDBA)
```

Create the users as SYS (grants on `V_$` views need SYS, `SYSTEM` is not enough):

```sql
CREATE USER mdba IDENTIFIED BY "<password>";   -- the gateway user
GRANT CREATE SESSION TO mdba;
GRANT SELECT ON sys.v_$session TO mdba;  GRANT SELECT ON sys.v_$sql TO mdba;      GRANT SELECT ON sys.v_$sqlstats TO mdba;
GRANT SELECT ON sys.v_$sqlarea TO mdba;  GRANT SELECT ON sys.v_$parameter TO mdba; GRANT EXECUTE ON sys.dbms_lock TO mdba;
GRANT ALTER SYSTEM TO mdba;                     -- only if you want to test kill
CREATE USER lab_app IDENTIFIED BY "<password>"; -- a workload schema
GRANT CREATE SESSION, CREATE TABLE, UNLIMITED TABLESPACE TO lab_app;
```

```bash
export ORACLE_DSN=127.0.0.1:1521/FREEPDB1 ORACLE_USER=mdba ORACLE_PASSWORD=... ORACLE_APP_USER=lab_app ORACLE_APP_PASSWORD=...
cd backend && for s in pileup_oracle_test oracle_top_sql_test oracle_gateway_e2e; do .venv/bin/python scripts/$s.py --dry-run; done
cd backend && .venv/bin/python scripts/oracle_top_sql_test.py --yes        # likewise the other two
docker rm -f mobile-dba-oracle                                             # when done (the image stays cached)
```

## Try it locally (no real database needed)

`backend/scripts/demo_lab.py` starts a throwaway PostgreSQL primary and standby on localhost, fills them with realistic
trouble (a lock pile-up `orders-api -> nightly-etl -> metabase` plus `billing-worker`, a CPU-bound dashboard query, a sleeping
job, a forgotten open transaction, a standby 250 MB behind, an inactive replication slot, a small workload for Top SQL) and runs the gateway on top. It prints a URL and an
operator token to enter in the app's Settings. Targets: "Demo primary" (kill enabled, so you can try cancel/terminate)
and "Demo standby". Temp directory, 127.0.0.1 only, trust auth, deleted on Ctrl-C.

```bash
cd backend && .venv/bin/python scripts/demo_lab.py --dry-run   # show the plan
cd backend && .venv/bin/python scripts/demo_lab.py             # needs local PostgreSQL 14+ binaries; --pg-bin DIR if not auto-found
```

The app allows plain `http` to localhost / local-network addresses (App Transport Security `NSAllowsLocalNetworking`) so it can
reach this gateway; use HTTPS for anything else. In **debug builds only**, launch arguments `-baseURL <url> -debugToken <token>`
preload the gateway and `-skipPush YES` skips the notification prompt; the UI test and screenshot script use these.

`scripts/take_screenshots.sh` boots a Simulator, starts the demo lab, runs the `MobileDBAUITests` screenshot test and writes
`docs/screenshots/*.png`. It needs Xcode with an iOS Simulator runtime (`xcodebuild -downloadPlatform iOS`), XcodeGen and
`backend/.venv`; on failure it keeps its logs and the test saves a `FAIL-*.png` plus the UI hierarchy (git-ignored).

## Run on a real iPhone (with real push notifications)

The app runs in the Simulator without any of this. To try it on your phone you need things only you can set up.

**Free Apple ID or paid?** A free Apple ID (a "Personal Team") is enough for everything **except push notifications**: all screens,
Face ID, and the Secure Enclave kill approval work. Apple only allows the Push Notifications capability for the paid Developer
Program, so with a free team Xcode fails with *"Personal development teams ... do not support the Push Notifications
capability"*. Build with `--no-push` (below) for that case. A free team's profile also expires after 7 days (rebuild to renew)
and allows 3 apps at a time. Do these once:

1. **Apple Developer Program membership** (paid), only if you want push; skip this and the APNs key (step 5) otherwise.
2. **Your Team ID**: developer.apple.com > Account > Membership details (10 characters, like `ABCDE12345`).
3. **Xcode signed in**: Xcode > Settings > Accounts > add your Apple ID. This Mac needs a signing identity; Xcode creates it.
4. **The iPhone**: connect it by USB, unlock it, tap **Trust**. Turn on **Settings > Privacy & Security > Developer Mode** and
   restart the phone (if the switch is missing, open Xcode > Window > Devices and Simulators with the phone connected, once).
5. **An APNs key**: developer.apple.com > Certificates, Identifiers & Profiles > **Keys** > + > name it, tick **Apple Push
   Notifications service (APNs)** > Continue > Register > **Download** the `.p8` (Apple lets you download it exactly once) and
   note its **Key ID**. Keep the file outside this repo and private: `chmod 600 ~/AuthKey_XXXXXXXXXX.p8`.
6. **Bundle ID**: `az.postgresql.mobiledba` must be free under your team. If Xcode says it is taken, change it in
   `ios/project.yml` and pass `BUNDLE_ID=...` to the script. The same ID is the APNs topic.

Then, with the phone and this Mac on the **same network** (no guest Wi-Fi / client isolation; a VPN can also get in the way):

```bash
export APNS_KEY_PATH=~/AuthKey_XXXXXXXXXX.p8 APNS_KEY_ID=XXXXXXXXXX
scripts/run_on_device.sh --team ABCDE12345 --dry-run   # checks the phone, Developer Mode, key; builds nothing
scripts/run_on_device.sh --team ABCDE12345             # build, install, start the demo lab, launch the app

# free Apple ID, no APNs key: build WITHOUT the push entitlement, and require the Face ID kill approval on the demo
scripts/run_on_device.sh --team ABCDE12345 --no-push --require-proof
```

Options: `--no-push` builds without the push entitlement (so a free team can sign it; no key needed); `--require-proof` makes "Demo
primary" demand the Secure Enclave kill approval and prints a one-time enrollment code (see "Kill approval proof"); `--release`
builds the Release configuration instead of Debug, which has no debug hooks, so the app cannot be preloaded: type the printed URL
and token into its Settings once (and expect the Notifications prompt, since only Debug builds can skip it). To open the project
in Xcode yourself with a free account, run `scripts/generate_project.sh --no-push` first. On the phone, the first time: if iOS says the developer is
untrusted, trust your Apple ID under Settings > General > VPN & Device Management; **Allow** Local Network (the app talks to the
demo gateway on this Mac) and **Allow** Notifications. The app opens already pointed at the gateway (a debug-build hook; the
URL and token are remembered, so you can reopen it later from the home screen while the lab is running).

In push mode the lab waits for the phone to register and only then creates the trouble, so the alerts arrive while the phone is
listening: replication (about 30 s), blocking (about 40 s), then long-running (about 70 s), each once, as notifications titled
like `Blocking on Demo primary`. Tap into the app to see the same thing on screen; Ctrl-C stops everything and deletes the lab.

The lab listens on **all interfaces** while it runs, so anyone on that network with the token can use it, including cancel and
terminate on the *demo* primary. The database is a throwaway; stop it when you are done.

If a push does not arrive, the lab prints the gateway's complaint as `[gateway] APNs <status> <reason>`:

| Message | Usually means |
|---|---|
| `403 InvalidProviderToken` | wrong `APNS_KEY_ID` or team, or the key is not an APNs key, or the `.p8` is not the one for that Key ID |
| `403 ExpiredProviderToken` | this Mac's clock is wrong |
| `400 BadDeviceToken` | environment mismatch: Debug builds use the APNs sandbox, App Store / TestFlight builds use production |
| `400 DeviceTokenNotForTopic` | `APNS_TOPIC` is not the app's bundle ID |
| `410 Unregistered` | the app was deleted; the gateway forgets that device |
| nothing at all | notifications not allowed on the phone, or Focus mode is on; or the phone never registered (look for "Phone registered") |

Status: the chain **registration -> trouble created -> alert detected -> request sent to Apple** has been run end to end with a
fake key (Apple answers `403 InvalidProviderToken`, as it should for a key it has never seen), and the script's refusals and the
app's environment hook are verified in the Simulator. Build, install and launch on a physical phone, and real push delivery, have
**not** been run yet.

## Build the app

Requires full Xcode (15+). Then:

```bash
brew install xcodegen
cd ios && xcodegen generate && open MobileDBA.xcodeproj
```

`scripts/generate_project.sh` does the same and adds `--no-push` for free Apple IDs (it blanks the generated entitlements file, which
is git-ignored). The app icon (a database with a heartbeat line) is drawn by `swift scripts/make_icon.swift` into
`ios/MobileDBA/Assets.xcassets`; edit that script and rerun it to change the icon.

## API

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/targets` | configured databases |
| GET | `/api/targets/{id}/sessions?state=&user=&min_seconds=` | all client sessions |
| GET | `/api/targets/{id}/long-running?min_seconds=60` | active / idle-in-transaction over threshold |
| GET | `/api/targets/{id}/blocking` | blockers and blocked sessions (flat) |
| GET | `/api/targets/{id}/wait-events?samples=5&interval_ms=200` | PostgreSQL: average active sessions by wait type/event, sampled (`samples * interval_ms <= 5000`); Oracle returns 501 |
| GET | `/api/targets/{id}/replication` | PostgreSQL: standbys, replication slots and lag with a severity per item; works on a primary or a standby; Oracle returns 501 |
| GET | `/api/targets/{id}/top-sql?order_by=total_time&limit=20&min_calls=1&include_monitoring=false&database=` | costliest statements: `pg_stat_statements` (PostgreSQL) or `v$sqlstats` (Oracle). `order_by`: `total_time, mean_time, calls, rows, reads, gets`, plus `cpu` (Oracle only) or `temp, wal` (PostgreSQL only; an unsupported one is a 422) |
| GET | `/api/targets/{id}/lock-tree` | blocking chains as a nested tree (root blocker → who it blocks → …) |
| POST | `/api/targets/{id}/sessions/{sid}/kill` | `{mode, confirm, dry_run}` |
| PUT | `/api/devices` | register APNs device token `{token, sandbox}` |
| DELETE | `/api/devices/{token}` | unregister a device |

## Roadmap

1. Oracle: wait classes, Data Guard lag, RAC (`gv$`); test other Oracle versions (12c, 19c)
2. Apple App Attest at enrollment (prove the key really lives in a Secure Enclave); a second approver for kills on production
3. Oracle RAC (`gv$session`), PG `pg_stat_statements`
