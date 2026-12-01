# mobile-dba

iPhone app for on-call DBA tasks on **PostgreSQL** and **Oracle**. You add a database in Settings (host, port, database or
service name, user, password) and the phone connects to it **directly**: no server in between. List sessions, find long-running
queries, blocking chains and the lock tree, watch wait events, replication and Top SQL, and (optionally) cancel or terminate a
session after reading the exact SQL and confirming with Face ID.

## Screenshots

Dark theme. The PostgreSQL screens run against the [demo lab](#try-it-locally-no-real-database-needed); the Oracle ones against a real Oracle Free 23ai.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/01-databases.png" width="230"><br><sub><b>Databases</b><br>what you added, and whether kill is on</sub></td>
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
    <td align="center"><img src="docs/screenshots/08-replication.png" width="230"><br><sub><b>Replication</b><br>standbys, replay lag and replication slots</sub></td>
    <td align="center"><img src="docs/screenshots/09-top-sql.png" width="230"><br><sub><b>Top SQL</b><br>costliest statements, ranked by total time, calls, spills ...</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/10-statement-detail.png" width="230"><br><sub><b>Statement detail</b><br>cost, rows, I/O, and Copy query</sub></td>
    <td align="center"><img src="docs/screenshots/11-direct-empty.png" width="230"><br><sub><b>First launch</b><br>add a database yourself</sub></td>
    <td align="center"><img src="docs/screenshots/12-direct-add-database.png" width="230"><br><sub><b>Add a database</b><br>type, host, port, name, user, password</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/13-direct-test-connection.png" width="230"><br><sub><b>Test connection</b><br>login and privilege check before saving</sub></td>
    <td align="center"><img src="docs/screenshots/14-direct-settings.png" width="230"><br><sub><b>Settings</b><br>the databases kept on the phone</sub></td>
    <td align="center"><img src="docs/screenshots/15-direct-postgresql-lock-tree.png" width="230"><br><sub><b>Direct: PostgreSQL</b><br>live lock tree, straight from the phone</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/16-direct-postgresql-top-sql.png" width="230"><br><sub><b>Direct: PostgreSQL</b><br>Top SQL from pg_stat_statements</sub></td>
    <td align="center"><img src="docs/screenshots/17-direct-oracle-lock-tree.png" width="230"><br><sub><b>Direct: Oracle</b><br>live lock tree from v$session</sub></td>
    <td align="center"><img src="docs/screenshots/18-direct-oracle-top-sql.png" width="230"><br><sub><b>Direct: Oracle</b><br>Top SQL from v$sqlstats</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/19-oracle-tablespaces.png" width="230"><br><sub><b>Oracle: Tablespaces</b><br>free and used space, fullest first</sub></td>
    <td align="center"><img src="docs/screenshots/20-oracle-tablespace-detail.png" width="230"><br><sub><b>Tablespace</b><br>usage chart and datafiles</sub></td>
    <td align="center"><img src="docs/screenshots/21-oracle-increase-datafile.png" width="230"><br><sub><b>Increase datafile</b><br>the exact SQL to read and copy</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/22-oracle-add-datafile.png" width="230"><br><sub><b>Add datafile</b><br>size, autoextend, file name</sub></td>
    <td></td>
    <td></td>
  </tr>
</table>

## How it works

In the app: Settings (gear) > **Add database**. Pick PostgreSQL or Oracle and fill in host or IP, port, database name (or Oracle
service name / SID), user and password. Tap **Test connection**: it logs in and reports what the account can and cannot do
(`pg_monitor`, `pg_signal_backend`, `pg_stat_statements`, `v$session`, `v$sqlstats`, `ALTER SYSTEM`), then Save.

```mermaid
flowchart LR
    A[iPhone app<br/>SwiftUI] -- PostgresNIO --> P[(PostgreSQL)]
    A -- OracleNIO --> O[(Oracle)]
```

The drivers are pure Swift ([PostgresNIO](https://github.com/vapor/postgres-nio), [OracleNIO](https://github.com/lovetodream/oracle-nio)),
so there is no libpq or Oracle client to install. The database must be reachable from the phone: the same network, or a VPN.

- **Connection per call.** Each screen opens a short-lived connection and closes it; nothing stays open in the background.
- **TLS.** Off, On (verify certificate) or On (don't verify, for a self-signed certificate).
- **Oracle login role.** *Connect as: Normal / SYSDBA / SYSOPER*. `SYS` can only log in as SYSDBA (or SYSOPER); with Normal the app
  explains ORA-28009 and says to change "Connect as". SYSDBA is full administrative access: prefer a dedicated monitoring user.
- **Passwords** live in this iPhone's Keychain (this device only, never in UserDefaults, a file or the repo). Everything else
  you enter is stored in the app's settings.

### Safety model

- **Read-only by default.** *Allow cancel / terminate sessions* and (Oracle) *Allow storage changes* are off per database until you turn them on in its settings.
- **See the SQL first.** On a session, the Action section shows the exact statement that will run (for example
  `SELECT pg_cancel_backend(35244);`) with a **Copy script** button; the confirmation shows it again, and nothing runs until you
  confirm. A **Dry run** changes nothing. Oracle has no per-statement cancel through SQL here, so both modes run
  `ALTER SYSTEM KILL SESSION 'sid,serial' IMMEDIATE`, and the script says so.
- **Face ID** (device passcode as the fallback) is asked fresh before every cancel or terminate, and it fails closed: a phone with
  no passcode or biometrics cannot kill. It is a gate on the phone only, there is no server to enforce it.
- **Use a dedicated low-privilege role.** PostgreSQL: `pg_monitor` (+ `pg_signal_backend` only if you turn kill on). Oracle: `CREATE
  SESSION` and `SELECT` on `v_$session`, `v_$sql`, `v_$sqlstats`, `v_$sqlarea`, `v_$parameter` (+ `ALTER SYSTEM` only for kill).
- A killed session cannot be restored. To take the ability away, turn the switch off, or revoke the database privilege.
- No push alerts and no audit log: those need a server, and there is none.

## What it shows

| Screen | PostgreSQL | Oracle |
|---|---|---|
| Sessions: All / Long / Blocking / Tree | `pg_stat_activity`, `pg_blocking_pids()` | `v$session` |
| Wait events | sampled average active sessions by wait type | not available |
| Replication | standbys, slots, lag, severities | not available |
| Top SQL | `pg_stat_statements` | `v$sqlstats` |
| Tablespaces: usage chart, grow a datafile, add a datafile | not available | `dba_tablespaces`, `dba_data_files`, `dba_free_space`, `dba_temp_files` |

The analysis (lock tree, filters, wait summary, replication severity, Oracle row mapping) is Swift code ported from the Python in
`backend/app/db` and checked against it (see Tests).

### Lock tree

Blocking chains as a nested tree: the root blocker, who it blocks, who waits on those. The root is the session you would terminate.

### Tablespaces (Oracle)

The pie-chart icon in an Oracle database's toolbar lists every tablespace, **fullest first**, with a stacked bar: used (green, orange from
85 %, red from 95 %), free inside the allocated space (blue) and what autoextend can still add (grey). The percentage is measured against
what the tablespace can grow to, so a 97 %-full tablespace with plenty of autoextend headroom is not reported as a problem.
Tap one for a donut chart and its datafiles (size, used, autoextend step and maximum). Temporary tablespaces use their tempfiles.

With *Allow storage changes* on, a datafile shows **Increase size…** and the tablespace shows **Add datafile…** (not for a bigfile
tablespace, which has exactly one file, so it can only be grown). Both screens show the exact statement first, with **Copy script**,
and nothing runs until you confirm and pass Face ID:

```sql
ALTER DATABASE DATAFILE '/u01/oradata/ORCL/users01.dbf' RESIZE 2048M;
ALTER TABLESPACE "USERS" ADD DATAFILE '/u01/oradata/ORCL/users02.dbf' SIZE 1024M AUTOEXTEND ON NEXT 128M MAXSIZE UNLIMITED;
ALTER TABLESPACE "USERS" ADD DATAFILE SIZE 1024M;   -- blank file name: Oracle Managed Files / ASM names it
```

Only growing is offered (shrinking can fail on data past the new end). Names are checked before they become SQL: file names may contain
letters, digits and `_ $ # . - / \ + : @`, tablespace names plain identifier characters, sizes are bounded, and the executor refuses any
statement that is not one of these shapes. The account needs `SELECT_CATALOG_ROLE` (or `SELECT` on `dba_tablespaces`, `dba_data_files`,
`dba_free_space`, `dba_temp_files`, `v_$temp_space_header`) to read, and `ALTER DATABASE` / `ALTER TABLESPACE` (or SYSDBA) to change;
*Test connection* tells you which of these it has. Free space in an undo tablespace counts expired undo as used until it is reclaimed.

### Replication lag (PostgreSQL)

Works against a primary or a standby (arrows icon in the database toolbar). On a **primary** it lists each standby
(`pg_stat_replication`: state, sync mode, lag in bytes and seconds) and every replication slot with the WAL it retains
(`pg_replication_slots`, including an inactive slot that holds WAL, the classic disk-full outage). On a **standby** it reports the
WAL receiver status, the replay backlog, replay lag and whether replay is paused. "Caught up" counts as zero lag even on an idle
primary, so a quiet system does not look broken. The role needs `pg_monitor` to see all columns.

| | warning | critical |
|---|---|---|
| replay lag | >= 10 s or >= 100 MiB behind | >= 60 s or >= 1 GiB behind |
| standby | not streaming, receiver down, replay paused | |
| slot | inactive; WAL needed may be removed (`unreserved`) | retains >= 10 GiB, inactive and retains >= 1 GiB, or WAL lost |

### Top SQL (PostgreSQL and Oracle)

Ranks the costliest statements (list icon in the database toolbar). Order by total time, average time, calls, rows, disk reads,
temp-file spills or WAL (PostgreSQL); Oracle offers total (elapsed) time, average, executions, rows, disk reads, logical reads and
CPU. Each statement shows its share of all recorded execution time, cache-hit rate and rows per call, and the detail screen has a
**Copy query** button for pasting into `psql` / `EXPLAIN`. The statistics are cumulative since the last reset, which the screen
shows. The app never resets them.

PostgreSQL needs the extension, and the screen says what is missing instead of failing:

```sql
-- postgresql.conf: shared_preload_libraries = 'pg_stat_statements'   (restart required)
CREATE EXTENSION pg_stat_statements;          -- in the database you connect to
GRANT pg_read_all_stats TO mobile_dba_ro;     -- or pg_monitor: otherwise other users' queries read "<insufficient privilege>"
```

Monitoring queries (the app's own, exporters, anything touching `pg_stat_activity` / replication views) are hidden so they do not
drown the real workload. Entries are per `(user, database, queryid)`, so the same text from two users appears twice.

**Oracle** reads `v$sqlstats`, the cheap per-`sql_id` view whose statistics survive a cursor aging out of `v$sql`. Differences:
no slowest/std-deviation, temp or WAL figures; the query text is the first 1000 characters; the parsing schema comes from
`v$sqlarea` only for the rows returned; recursive SQL parsed by dictionary schemas (`SYS`, `SYSTEM`, `DBSNMP`, ...) is hidden.
It needs Oracle 12.1+ and `SELECT` on `sys.v_$sqlstats` and `sys.v_$sqlarea` (or `SELECT_CATALOG_ROLE`); without them the screen
shows the grant to run. Single instance (`v$`, not `gv$`). `ELAPSED_TIME` is *database time*, so idle waits such as
`DBMS_SESSION.SLEEP` are not counted. Verified against Oracle Free 23ai (23.26.4); other versions are untested.

## Run on a real iPhone

The app has no push or other special capability, so a **free Apple ID** (a "Personal Team") can sign it. A free team's profile
expires after 7 days (rebuild to renew) and allows 3 apps at a time. Do these once:

1. **Your Team ID**: developer.apple.com > Account > Membership details (10 characters, like `ABCDE12345`), or Xcode > Settings > Accounts.
2. **Xcode signed in**: Xcode > Settings > Accounts > add your Apple ID.
3. **The iPhone**: connect it by USB, unlock it, tap **Trust**. Turn on **Settings > Privacy & Security > Developer Mode** and restart
   the phone (if the switch is missing, open Xcode > Window > Devices and Simulators with the phone connected, once).
4. **Bundle ID**: `az.postgresql.mobiledba` must be free under your team. If Xcode says it is taken, change it in `ios/project.yml`
   and pass `BUNDLE_ID=...` to the script.

```bash
scripts/run_on_device.sh --team ABCDE12345 --dry-run   # checks the phone and Developer Mode; builds nothing
scripts/run_on_device.sh --team ABCDE12345 --release   # build, install and launch (drop --release for a Debug build)
```

On the phone, the first time: if iOS says the developer is untrusted, trust your Apple ID under Settings > General > VPN & Device
Management, and **Allow** Local Network if the database is on your LAN. Your saved databases survive reinstalls.

## Build the app

Requires full Xcode (15+). Then:

```bash
brew install xcodegen
scripts/generate_project.sh && open ios/MobileDBA.xcodeproj
```

The app icon (a database with a heartbeat line) is drawn by `swift scripts/make_icon.swift` into `ios/MobileDBA/Assets.xcassets`; edit
that script and rerun it to change the icon.

## Tests

| What | How |
|---|---|
| Swift unit tests (analysis port vs Python, saved-database compatibility, kill script) | `xcodebuild test -project ios/MobileDBA.xcodeproj -scheme MobileDBA -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:MobileDBATests` |
| Python unit tests (the reference logic) | `cd backend && python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt && .venv/bin/python -m pytest` |
| Direct drivers against REAL servers | the same `xcodebuild test`, with `TEST_RUNNER_DIRECT_PG_HOST/PORT/DB/USER/PASSWORD` and/or `TEST_RUNNER_DIRECT_ORA_HOST/PORT/SERVICE/USER/PASSWORD` (plus `..._LOW_USER/LOW_PASSWORD`, `..._ORA_SYS_PASSWORD` for the SYSDBA test, and `..._ORA_SCRATCH_TS` / `..._ORA_BIGFILE_TS`: a SMALLFILE and a BIGFILE scratch tablespace the tablespace tests grow); skipped when unset |
| The whole app, end to end in the Simulator | `scripts/direct_e2e.sh` (below) |

**Cross-language equivalence.** `backend/scripts/make_swift_fixtures.py` runs the real Python functions over seeded random inputs and
writes `ios/MobileDBATests/Fixtures/analysis_cases.json`; `AnalysisEquivalenceTests` feeds the same inputs to the Swift port and
requires identical output (1e-9 tolerance on numbers). Regenerate the fixtures after changing `base.py`, `waits.py`, `replication.py`
or `oracle.py` row mapping, and commit them with the change.

**End to end.** `scripts/direct_e2e.sh` holds a real lock pile-up on each database you give it, drives the app on a fresh Simulator
(empty state, add the database, test connection, lock tree, kill off by default, Top SQL, wait events, turn kill on, terminate a
session), then cleans up. One engine at a time; each pile-up is started right before its test because its sessions carry a
120 s `lock_timeout`:

```bash
DIRECT_PG_HOST=127.0.0.1 DIRECT_PG_PORT=5432 DIRECT_PG_DB=postgres DIRECT_PG_USER=... DIRECT_PG_PASSWORD=... \
DIRECT_ORA_HOST=... DIRECT_ORA_PORT=1521 DIRECT_ORA_SERVICE=FREEPDB1 DIRECT_ORA_USER=... DIRECT_ORA_PASSWORD=... \
  scripts/direct_e2e.sh            # --dry-run prints the plan; APPEARANCE=light for a light theme
```

The Tablespaces screen has its own UI test on a real Oracle (`DirectAccessTests/testOracleTablespaces`: list, chart, then grow a datafile and
add one on a scratch SMALLFILE tablespace); it needs `TEST_RUNNER_DIRECT_ORA_*` plus `..._SCRATCH_TS` and `..._SHOW_TS`.

### Lock pile-up scripts (PostgreSQL and Oracle)

`backend/scripts/pileup_test.py` (PostgreSQL) and `pileup_oracle_test.py` (Oracle) build a real 3-level blocking chain and check the
lock tree against it (they share `pileup_common.py`); `hold_pileup.py pg|oracle` holds one until you stop it (used by the end-to-end test):

```
S1 holds K1  ->  S2 (holds K2, waits K1) -> S3 (waits K2)
             \->  S4 (waits K1)
```

PostgreSQL uses session-level **advisory locks** and Oracle uses `DBMS_LOCK` user locks, so neither creates tables or touches data.
Test sessions are tagged (`application_name` / `MODULE` = `mobile-dba-pileup-<id>`), use a random lock namespace and have lock and idle
timeouts, so they clean up on their own even if the script is killed. Rollback = close S1.

```bash
cd backend
export PGHOST=... PGPORT=5432 PGUSER=... PGDATABASE=postgres      # libpq env or ~/.pgpass: no password on the command line
.venv/bin/python scripts/pileup_test.py --dry-run                 # connect, show the plan, create nothing
.venv/bin/python scripts/pileup_test.py                           # asks to confirm (or pass --yes)

export ORACLE_USER=... ORACLE_PASSWORD=... ORACLE_DSN=host:1521/service_name
.venv/bin/python scripts/pileup_oracle_test.py --dry-run          # preflight: privileges, version, RAC note; creates nothing
```

The Oracle test user needs `CREATE SESSION`, `SELECT` on `v_$session` / `v_$sql` (or `SELECT_CATALOG_ROLE`) and `EXECUTE` on `sys.dbms_lock`.
`v$session` is per instance: on RAC connect to one instance, not the SCAN listener.

### Testing against a real Oracle (Docker)

**Use a test database.** `pileup_oracle_test.py` creates tagged sessions; `oracle_top_sql_test.py` runs a workload as an application schema
(one scratch table `LAB_TOPSQL_<id>` it drops again; every ordering, units, filters, the missing-grant message, injection).
Credentials come from the environment, never arguments. A disposable Oracle Free server (the `slim-faststart` image is pre-initialized;
about 6 GB on disk):

```bash
docker run -d --name mobile-dba-oracle -p 127.0.0.1:1521:1521 -e ORACLE_PASSWORD="$(openssl rand -base64 18)" gvenzl/oracle-free:slim-faststart
docker logs mobile-dba-oracle 2>&1 | grep "DATABASE IS READY TO USE"      # then connect to service FREEPDB1 as SYS (SYSDBA)
```

Create the users as SYS (grants on `V_$` views need SYS, `SYSTEM` is not enough):

```sql
CREATE USER mdba IDENTIFIED BY "<password>";   -- the monitoring user
GRANT CREATE SESSION TO mdba;
GRANT SELECT ON sys.v_$session TO mdba;  GRANT SELECT ON sys.v_$sql TO mdba;      GRANT SELECT ON sys.v_$sqlstats TO mdba;
GRANT SELECT ON sys.v_$sqlarea TO mdba;  GRANT SELECT ON sys.v_$parameter TO mdba; GRANT EXECUTE ON sys.dbms_lock TO mdba;
GRANT ALTER SYSTEM TO mdba;                     -- only if you want to test kill
GRANT SELECT_CATALOG_ROLE TO mdba;               -- the Tablespaces screen (reading)
GRANT ALTER DATABASE, ALTER TABLESPACE TO mdba; -- only if you want to test resizing / adding datafiles
CREATE USER lab_app IDENTIFIED BY "<password>"; -- a workload schema
GRANT CREATE SESSION, CREATE TABLE, UNLIMITED TABLESPACE TO lab_app;
```

```bash
export ORACLE_DSN=127.0.0.1:1521/FREEPDB1 ORACLE_USER=mdba ORACLE_PASSWORD=... ORACLE_APP_USER=lab_app ORACLE_APP_PASSWORD=...
cd backend && .venv/bin/python scripts/oracle_top_sql_test.py --dry-run && .venv/bin/python scripts/oracle_top_sql_test.py --yes
docker rm -f mobile-dba-oracle                                             # when done (the image stays cached)
```

### Try it locally (no real database needed)

`backend/scripts/demo_lab.py` starts a throwaway PostgreSQL primary and standby on localhost and fills them with realistic trouble: a
lock pile-up (`orders-api -> nightly-etl -> metabase`, plus `billing-worker`), a CPU-bound dashboard query, a sleeping job, a forgotten
open transaction, a standby ~270 MB behind, an inactive replication slot, and a small workload for Top SQL. It prints the two servers
to add in the app (user `postgres`, database `postgres`, TLS off, any password: trust auth). Temp directory, 127.0.0.1 only,
deleted on Ctrl-C.

```bash
cd backend && .venv/bin/python scripts/demo_lab.py --dry-run   # show the plan
cd backend && .venv/bin/python scripts/demo_lab.py             # needs local PostgreSQL 14+ binaries; --pg-bin DIR if not auto-found
```

`scripts/take_screenshots.sh` boots a Simulator (dark by default), starts the demo lab, runs the screenshot UI test (it adds the two
servers through the add-database form) and writes the PNGs to `docs/screenshots/`. It needs Xcode with an iOS Simulator runtime
(`xcodebuild -downloadPlatform iOS`), XcodeGen and `backend/.venv`. On failure it keeps its logs and the test saves a `FAIL-*.png`
(git-ignored). `backend/scripts/top_sql_lab.py` verifies the PostgreSQL Top SQL queries on a real throwaway cluster.

## Roadmap

1. Oracle: wait classes, Data Guard lag, RAC (`gv$`); test other Oracle versions (12c, 19c); a real per-statement cancel (`ALTER SYSTEM CANCEL SQL`, 19c+)
2. A second approver for kills on production (needs a server, so out of scope for direct mode)
