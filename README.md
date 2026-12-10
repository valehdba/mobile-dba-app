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
  <tr>
    <td align="center"><img src="docs/screenshots/23-oracle-health.png" width="230"><br><sub><b>Oracle: Health</b><br>what needs attention, worst first</sub></td>
    <td align="center"><img src="docs/screenshots/24-oracle-health-limits.png" width="230"><br><sub><b>Limits</b><br>sessions, processes, recovery area</sub></td>
    <td align="center"><img src="docs/screenshots/25-oracle-alert-log.png" width="230"><br><sub><b>Alert log</b><br>ORA- / TNS- errors, newest first</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/26-oracle-accounts.png" width="230"><br><sub><b>Accounts</b><br>locked, expired and expiring</sub></td>
    <td align="center"><img src="docs/screenshots/27-oracle-long-operations.png" width="230"><br><sub><b>Long operations</b><br>running jobs with progress</sub></td>
    <td></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/28-session-state-filter.png" width="230"><br><sub><b>Session state filter</b><br>All / Active / Inactive / Idle in transaction</sub></td>
    <td align="center"><img src="docs/screenshots/29-log-viewer.png" width="230"><br><sub><b>Log viewer</b><br>PostgreSQL server log, newest at the bottom</sub></td>
    <td align="center"><img src="docs/screenshots/30-log-search.png" width="230"><br><sub><b>Search the whole log</b><br>matches highlighted, newest first</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/31-log-oracle-alert-log.png" width="230"><br><sub><b>Oracle alert log</b><br>the same viewer, from v$diag_alert_ext</sub></td>
    <td></td>
    <td></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/32-session-search.png" width="230"><br><sub><b>Session search</b><br>words, field prefixes, exclusions</sub></td>
    <td align="center"><img src="docs/screenshots/33-session-sort.png" width="230"><br><sub><b>Session sort</b><br>e.g. the session that blocks others, first</sub></td>
    <td align="center"><img src="docs/screenshots/34-status-dots.png" width="230"><br><sub><b>Status on the list</b><br>a dot and the worst problem per database</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/35-postgresql-health.png" width="230"><br><sub><b>PostgreSQL: Health</b><br>what needs attention, worst first</sub></td>
    <td align="center"><img src="docs/screenshots/36-postgresql-health-vacuum.png" width="230"><br><sub><b>Dead rows, transactions</b><br>the figures behind it</sub></td>
    <td align="center"><img src="docs/screenshots/37-postgresql-health-ok.png" width="230"><br><sub><b>A healthy server</b><br>says so</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/38-groups-home.png" width="230"><br><sub><b>Groups</b><br>Production, Staging ... each with its worst status</sub></td>
    <td align="center"><img src="docs/screenshots/39-groups-folded.png" width="230"><br><sub><b>A folded group</b><br>only its header and status stay</sub></td>
    <td align="center"><img src="docs/screenshots/40-groups-manage.png" width="230"><br><sub><b>Manage groups</b><br>rename, merge, reorder, delete</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/41-group-field.png" width="230"><br><sub><b>Group field</b><br>type a name or pick an existing group</sub></td>
    <td></td>
    <td></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/42-ssh-form.png" width="230"><br><sub><b>SSH settings</b><br>host, port, user, password, and a login test that shows the server's key</sub></td>
    <td align="center"><img src="docs/screenshots/43-ssh-trust-key.png" width="230"><br><sub><b>Trust the server's key</b><br>asked the first time; refused if it ever changes</sub></td>
    <td align="center"><img src="docs/screenshots/44-ssh-terminal.png" width="230"><br><sub><b>SSH tab</b><br>a real terminal next to All / Long / Blocking / Tree</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/45-storage-tables.png" width="230"><br><sub><b>PostgreSQL storage</b><br>biggest databases and tables</sub></td>
    <td align="center"><img src="docs/screenshots/46-storage-vacuum-unused.png" width="230"><br><sub><b>Vacuum and unused indexes</b><br>what to look at first</sub></td>
    <td align="center"><img src="docs/screenshots/47-oracle-dataguard-asm.png" width="230"><br><sub><b>Data Guard and ASM</b><br>says plainly when there is neither</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/48-execution-plan.png" width="230"><br><sub><b>Execution plan</b><br>EXPLAIN without running the statement</sub></td>
    <td align="center"><img src="docs/screenshots/49-auto-refresh.png" width="230"><br><sub><b>Auto-refresh</b><br>every 5 / 10 / 30 s, with the time of the last update</sub></td>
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
| Sessions: All / Long / Blocking / Tree, with a state filter, search and sort | `pg_stat_activity`, `pg_blocking_pids()` | `v$session` |
| Database log: tail, follow, search | the server log files (`pg_ls_logdir()`, `pg_read_binary_file()`) | the alert log (`v$diag_alert_ext`) |
| Wait events | sampled average active sessions by wait type | sampled from `v$session`, by wait class (`CPU` when not waiting) |
| Replication | standbys, slots, lag, severities | not available |
| Top SQL | `pg_stat_statements` | `v$sqlstats` |
| Tablespaces: usage chart, grow a datafile, add a datafile | not available | `dba_tablespaces`, `dba_data_files`, `dba_free_space`, `dba_temp_files` |
| Health overview | connections, transaction ID age, dead rows, prepared transactions, replication, archiver (`pg_stat_*`, `pg_database`) | instance, limits, recovery area, archiving (`v$instance`, `v$resource_limit`, `v$recovery_file_dest`, `v$archive_dest`) |
| Alert log errors | not available | `v$diag_alert_ext` |
| RMAN backups | not available | `v$rman_backup_job_details` |
| Long operations | not available | `v$session_longops` |
| Locked and expiring accounts | not available | `dba_users` |

The analysis (lock tree, filters, wait summary, replication severity, Oracle row mapping) is Swift code ported from the Python in
`backend/app/db` and checked against it (see Tests).

### Groups

Give a database a **group** ("Production", "Staging", "Customers A" ...) in its settings: type a name, or tap the folder icon to pick one that exists.
The home list then has a section per group, each with its count and its **worst status** ("1 critical · 1 unreachable", "All healthy"); databases with no
group are listed under *Ungrouped*. Tap a group's header to fold it (its status stays visible; the folded state is remembered). Without any group the
list looks exactly as before.

- Group names ignore case ("production" joins "Production" and keeps the first spelling), are tidied (extra spaces collapsed, at most 40 characters) and may contain any letters.
- Databases inside a group are sorted by name; the groups are alphabetical until you order them.
- **Settings > Databases > Manage groups**: tap a group to rename it (a name that already exists merges the two; a renamed group keeps its place and stays folded),
  *Edit* to drag the groups into the order you want, swipe to delete. Deleting a group never deletes a database: its databases just become ungrouped.
- Groups are stored on the phone with the databases (no password is involved).

### Status on the databases list

Every saved database shows a dot and one line: **Healthy**, or the worst problem ("+2 more" counts the rest). The list checks all databases in
parallel when it opens, when you come back to it, on pull-to-refresh and every minute while it is on screen (never more than once every 15 seconds
per database), using one short connection each.

| Dot | Meaning |
|---|---|
| green | no problem found |
| orange / red | a warning / a critical problem, with the reason |
| `wifi.slash` red | cannot connect or log in, and why (nothing listening, no answer, TLS, wrong password ...) |
| grey `?` | connected, but this user cannot read what the check needs; the line says which grant |

PostgreSQL checks connections against `max_connections` (warning from 80 %, critical from 90 %), the longest idle-in-transaction session (5 min /
30 min), blocked sessions (30 s / 5 min), transaction ID age (1,000 / 1,500 million, wraparound is near 2,100 million) and a failing WAL archiver.
Without `pg_monitor` (or `pg_read_all_stats`) PostgreSQL hides other users' sessions, so the idle-in-transaction and blocked checks only see this user's own.
Oracle runs the same rules as the Health screen (instance state, sessions and processes, recovery area, failing archive destination, archive log mode,
backup age) without its two slow dictionary scans, and needs `SELECT_CATALOG_ROLE`.

### Auto-refresh

The **Refresh** menu on the session lists (All, Long, Blocking, Tree) reloads them every 5, 10 or 30 seconds, and shows when they were last updated. It is **off** by default, because every reload is a new connection to the database.
It stops by choosing Off, and it does not reload while the app is in the background or on the SSH tab. Changing tab, threshold or interval restarts the timer.

### Share a snapshot

On every session tab, **Copy as text** and **Share** turn what is on screen (after the filter, search and sort) into plain text for a ticket or chat: a header with the database, engine and time, then one line per session
(`#12 alice@orders app=psql active 1m 5s waiting: Lock/relation blocked by #3`); the Tree is indented so it shows who holds up whom. **SQL text is left out unless you switch on "Include SQL text in snapshot"**, because it can contain
data; when included it is flattened to one line and cut at 200 characters.

### App lock

Settings > **Lock the app with Face ID** (off by default). When on, the app asks for Face ID, or the device passcode, when it opens and whenever you come back to it from the background; until then nothing of the app is on screen, in the app switcher or in the accessibility tree,
and any open SSH terminal ends. Turning the lock on or off asks first: on, so a phone that cannot authenticate never locks you out; off, so someone holding an unlocked phone cannot just remove it.
Checked in the Simulator (which has no Face ID): the setting persists, a refused Face ID keeps the cover, an accepted one opens the app. The real Face ID prompt was not exercised.

### Languages: English, Azerbaijani, Turkish

The interface follows the iPhone's language (iOS Settings > MobileDBA > Language, or the system language). The 236 fixed labels, titles, buttons and explanations are in `ios/MobileDBA/Localizable.xcstrings` for `az` and `tr`.
Database terms that are normally left in English (SQL, WAL, ASM, RMAN, TLS, tablespace, vacuum ...) stay as they are. **Not translated:** sentences built from values (some error messages and health findings, counts and durations),
the database's own messages, and the Face ID prompt text. **The translations were written by an AI and have not been reviewed by a native speaker**: corrections are welcome, edit the catalog (Xcode's String Catalog editor) and the tests still apply.

### iPad, rotation and the Tools sheet

The app runs on iPad and in landscape. The database screen has one **Tools** button on every screen size (a phone's title bar and a tablet's toolbar cannot hold about thirty icons): it opens a sheet with the tools grouped by purpose, the last four used on top and a search field.
The screens are standard lists and forms, which iOS lays out for the width; there is no separate two-column iPad layout.
Checked on an iPad Pro 11" and an iPhone simulator, portrait and landscape. Not checked: Split View / Slide Over multitasking sizes, and the layout on a real iPad.

### Session state filter

On the **All** and **Blocking** lists, the *Show* menu picks which sessions to see, with a count next to each choice: **All**, **Active** (running
something right now), **Inactive** (connected and idle, not in a transaction) and, on PostgreSQL, **Idle in transaction** (holding a transaction
open while doing nothing: the usual cause of blocked vacuum and lock pile-ups). If the filter hides everything, the screen says how many sessions
it is hiding. Long is already active / idle-in-transaction by definition, and the Tree shows blocking chains only, so the menu is not shown there.

### Session search and sort

The All, Long and Blocking lists have a search bar and a *Sort* menu. Both work on the sessions already fetched (no extra query), after the
state filter, and a line says "12 of 80 sessions" when they narrow the list. Each matching row says where the search matched ("matches: program").

**Search** looks for every word in the user, database, program, client, state, wait event, SQL text and id (case- and accent-insensitive,
matched literally, so `%`, `(`, `*` are just characters). Words are ANDed; refine them with:

| Type | Meaning |
|---|---|
| `user:app_orders` | only look in one field: `user`, `db`, `app` (`program`), `client` (`host`), `state`, `wait`, `sql` (`query`), `id` (`pid`, `sid`) |
| `-pg_sleep`  `-user:postgres` | leave out sessions that match |
| `"select count"` | a phrase with spaces (the keyboard's curly quotes work too) |
| `id:223,` | part of an Oracle `sid,serial#` |

**Sort**: Default (as fetched), Longest first, Shortest first, User, Database, State (active, then idle in transaction, then idle),
Blocking others (the most blocked first, then the longest) and Session id (numeric). Sessions with no value for the field go last, and equal
sessions keep their order.

### Database log viewer (document icon in the toolbar)

Reads the database's log from the phone, like `tail -n 100 -f`, and searches it.

- **Tail**: the last 100 lines (500 or 1000 from the menu), opening at the newest. Warnings and errors are orange, `FATAL` / `PANIC` and the
  serious ORA- errors red; a statement that spans lines stays one entry.
- **Follow** (play button): fetches what was appended every 2 seconds and keeps the newest line in view. Pause it to read. If the file is
  truncated it starts again from a fresh tail; if PostgreSQL rotates to a new file a banner offers to switch; a burst larger than one read says
  how much it skipped; a failed poll shows a notice without clearing the screen.
- **Search**: the field filters the lines on screen as you type (case-insensitive, matches highlighted, with a count), and *Search the whole log*
  goes further back: PostgreSQL reads the file backwards in 1 MiB steps (up to 32 MiB, stopping at 200 matches), Oracle searches on the server.
  Text is matched literally, so `%`, `/`, `(`, `*` are just characters.
- **Menu**: choose the file (PostgreSQL lists them newest first), the number of lines, *Warnings and errors only*, and copy the visible lines.

PostgreSQL needs `logging_collector = on` (otherwise there are no files and the screen says so), `pg_monitor` to list the files and
`pg_read_server_files` (or a superuser) to read them. A file name is only ever taken from `pg_ls_logdir()`, never from input, so a path
cannot be steered outside the log directory. Oracle needs `GRANT SELECT ON sys.v_$diag_alert_ext`. In a pluggable database you see only that
PDB's messages; connect to the root service for the instance's. Verified against PostgreSQL 18 and Oracle Free 23ai, including rotation,
truncation, partial last lines, multi-byte text and refused path tricks.

### Siri and Shortcuts

Say **"Are my databases healthy in MobileDBA"** (or "Check my databases in MobileDBA"), or use the **Check database status** action in the Shortcuts app and pick one database, one group, or leave both empty.
It runs the same check as the dots on the home list and answers in words without opening the app: *"2 of 5 databases need attention. Orders is critical. Billing cannot be reached. 3 are healthy."*
The answer is database names and levels only, nothing else, because it may be heard by others. The phone has to be unlocked, and **if you turned on the app lock (Face ID), it will not read anything aloud**: Siri must not be an
easier way in than the app. Read-only.

### Extensions (PostgreSQL, Tools > Extensions)

What is installed against what the server has files for. After a server upgrade an extension stays at its old version until it is updated (an old `pg_stat_statements` is what made Top SQL fail for one user); this lists those, with the **`ALTER EXTENSION ... UPDATE;` statement to copy**. It never runs it. It also names extensions the server has but this database does not (`pg_stat_statements`, `pg_buffercache`, `pgstattuple`, `pg_trgm`). Verified on PostgreSQL 15, 17 and 18.

<table><tr>
<td align="center"><img src="docs/screenshots/111-extensions.png" width="230"><br><sub><b>Extensions</b></sub></td>
<td align="center"><img src="docs/screenshots/112-query-changes.png" width="230"><br><sub><b>Query changes</b></sub></td>
<td align="center"><img src="docs/screenshots/113-table-detail.png" width="230"><br><sub><b>Table detail</b></sub></td>
<td align="center"><img src="docs/screenshots/114-drop-user.png" width="230"><br><sub><b>Drop a user (refused: it owns a table)</b></sub></td>
<td align="center"><img src="docs/screenshots/115-backups.png" width="230"><br><sub><b>Backups (pgBackRest over SSH)</b></sub></td>
<td align="center"><img src="docs/screenshots/116-ssh-commands.png" width="230"><br><sub><b>Saved SSH commands</b></sub></td>
<td align="center"><img src="docs/screenshots/117-vacuum-holders.png" width="230"><br><sub><b>What holds vacuum back</b></sub></td>
<td align="center"><img src="docs/screenshots/118-bloat.png" width="230"><br><sub><b>Bloat estimate</b></sub></td>
<td align="center"><img src="docs/screenshots/119-logical-replication.png" width="230"><br><sub><b>Logical replication</b></sub></td>
<td align="center"><img src="docs/screenshots/120-databases.png" width="230"><br><sub><b>Databases side by side</b></sub></td>
<td align="center"><img src="docs/screenshots/121-security-check.png" width="230"><br><sub><b>Security check</b></sub></td>
<td align="center"><img src="docs/screenshots/122-partitions.png" width="230"><br><sub><b>Partitions</b></sub></td>
<td align="center"><img src="docs/screenshots/123-tools-sheet.png" width="230"><br><sub><b>Tools by purpose, with search</b></sub></td>
<td align="center"><img src="docs/screenshots/124-foreign-key-index.png" width="230"><br><sub><b>Foreign key without an index</b></sub></td>
<td align="center"><img src="docs/screenshots/125-sequences.png" width="230"><br><sub><b>Sequences vs their columns</b></sub></td>
<td align="center"><img src="docs/screenshots/126-io.png" width="230"><br><sub><b>I/O by kind of process</b></sub></td>
<td align="center"><img src="docs/screenshots/127-config-advice.png" width="230"><br><sub><b>Configuration advice</b></sub></td>
<td align="center"><img src="docs/screenshots/128-database-report.png" width="230"><br><sub><b>Database report</b></sub></td>
<td align="center"><img src="docs/screenshots/129-config-history.png" width="230"><br><sub><b>Configuration history</b></sub></td>
<td align="center"><img src="docs/screenshots/130-server-resources.png" width="230"><br><sub><b>Server resources over SSH</b></sub></td>
<td align="center"><img src="docs/screenshots/131-planner-statistics.png" width="230"><br><sub><b>Planner statistics</b></sub></td>
<td align="center"><img src="docs/screenshots/132-connection-string.png" width="230"><br><sub><b>Add a database from a connection string</b></sub></td>
<td align="center"><img src="docs/screenshots/133-oracle-undo-usage.png" width="230"><br><sub><b>Oracle: Undo usage</b><br>undo held by each session, with its SID</sub></td>
<td align="center"><img src="docs/screenshots/134-server-load-oracle.png" width="230"><br><sub><b>Oracle: Server load</b><br>host CPU, load, I/O and sessions, live</sub></td>
<td align="center"><img src="docs/screenshots/135-server-load-postgres.png" width="230"><br><sub><b>PostgreSQL: Server load</b><br>sessions on CPU, I/O, WAL and rates, live</sub></td>
<td align="center"><img src="docs/screenshots/136-waits-by-session-oracle.png" width="230"><br><sub><b>Oracle: Waits by session</b><br>a row-lock wait and who blocks it</sub></td>
<td align="center"><img src="docs/screenshots/137-waits-by-session-postgres.png" width="230"><br><sub><b>PostgreSQL: Waits by session</b><br>each active session and what it waits on</sub></td>
<td align="center"><img src="docs/screenshots/138-top-sql-cpu-oracle.png" width="230"><br><sub><b>Oracle: Top SQL by CPU</b><br>CPU per statement, and who is on CPU now</sub></td>
<td align="center"><img src="docs/screenshots/139-top-sql-cpu-postgres.png" width="230"><br><sub><b>PostgreSQL: Top SQL by CPU</b><br>estimated CPU per statement</sub></td>
<td align="center"><img src="docs/screenshots/140-top-sql-io-oracle.png" width="230"><br><sub><b>Oracle: Top SQL by I/O</b><br>bytes read and written per statement</sub></td>
<td align="center"><img src="docs/screenshots/141-top-sql-io-postgres.png" width="230"><br><sub><b>PostgreSQL: Top SQL by I/O</b><br>reads, writes, temp spills and wait time</sub></td>
</tr></table>

### Fleet (home list > the grid button)

Every saved database **side by side**: level, version, **primary or standby**, uptime, total size, and connections used against the limit, worst first (or by name, size, connection use). **Share** gives a handover text with names, levels and numbers only: no host, user or error text. A database that cannot be reached is shown as such, with nothing invented, and never holds the others back.

<table><tr>
<td align="center"><img src="docs/screenshots/110-fleet.png" width="230"><br><sub><b>Fleet</b></sub></td>
</tr></table>

### WAL and checkpoints (PostgreSQL, Tools > WAL & checkpoints)

Checkpoints **on schedule against forced by WAL volume** (the classic cause of write stalls), WAL written, the share of **full-page images** (and whether `wal_compression` would help), WAL buffers full, the **live WAL rate** while the screen is open, and the settings that decide all of it, in one place. History gets a **WAL written per minute** chart. Reads `pg_stat_checkpointer` (PostgreSQL 17 and later) or `pg_stat_bgwriter`, so it is right on each version: verified on PostgreSQL 15, 17 and 18.

<table><tr>
<td align="center"><img src="docs/screenshots/109-wal-checkpoints.png" width="230"><br><sub><b>WAL and checkpoints</b></sub></td>
</tr></table>

### Index hints (PostgreSQL, Tools > Indexes)

Indexes that cost something and give nothing: **duplicates** (the same index under two names), indexes **covered by a longer one** (or by a unique one), indexes **never used** (with how many days the usage statistics cover, because "never used in two hours" proves nothing), and big tables that are **read in full over and over** (a column nobody indexed). Every finding opens to the index definitions (copyable, so an index can be built again) and says what to check before dropping. Read-only: it never creates or drops anything. Verified on PostgreSQL 15, 17 and 18.

<table><tr>
<td align="center"><img src="docs/screenshots/108-index-hints.png" width="230"><br><sub><b>Index hints</b></sub></td>
</tr></table>

### Fix from Risks (PostgreSQL, Tools > Risks)

With **Allow maintenance** switched on, two findings of the Risks screen can be fixed from the phone: an **invalid index** (a failed `CREATE INDEX CONCURRENTLY`) is dropped with `DROP INDEX CONCURRENTLY`, and an **inactive replication slot** that keeps WAL back is dropped. Both **cannot be undone**, so each shows the exact SQL, needs the typed name and Face ID, and goes in the change log; an index is shown as it was so it can be built again, and a slot needs one more "I know nothing needs this slot" switch and says what depended on it may have to be rebuilt. An index that is valid, being built right now, a primary key or behind a constraint, and a slot that is in use, are never dropped. "Done" means it was read back and is really gone.

<table><tr>
<td align="center"><img src="docs/screenshots/105-risk-fix-index.png" width="230"><br><sub><b>Drop a broken index</b></sub></td>
<td align="center"><img src="docs/screenshots/106-risk-fix-slot.png" width="230"><br><sub><b>Drop an unused slot</b></sub></td>
</tr></table>

### Autovacuum and wraparound (PostgreSQL, Tools > Autovacuum)

Is autovacuum keeping up? The autovacuum workers running now (the **emergency** ones, "to prevent wraparound", are marked), the tables with the **oldest transaction IDs** against the 2,100 million wraparound limit, the tables whose dead rows are well past the point where autovacuum should have cleaned them (or that autovacuum is switched off for), and from the history the app keeps, **how many transaction IDs the database uses a day and when that would reach the limit**. When wraparound is closer than your warning days the status dot and the alerts say so. Read-only: use Tools > Maintenance to vacuum a table.

<table><tr>
<td align="center"><img src="docs/screenshots/103-autovacuum.png" width="230"><br><sub><b>What needs attention</b></sub></td>
<td align="center"><img src="docs/screenshots/104-autovacuum-behind.png" width="230"><br><sub><b>Tables behind</b></sub></td>
</tr></table>

### Maintenance (PostgreSQL, Tools > Maintenance)

Switch on **Allow maintenance** in the database form (off by default; an imported database never arrives with it on). Then the tables that most need it come first (dead rows, last vacuum and analyze), and one table offers **VACUUM**, **VACUUM + ANALYZE**, **ANALYZE** and **REINDEX CONCURRENTLY**. Each goes through a **check that changes nothing**, the exact statement, a typed table name and Face ID, runs with the job's progress shown, and is **confirmed from the table's own statistics** afterwards. These statements cannot run in a transaction, so instead of a rollback it uses a 5 second lock timeout (a locked table fails at once), refuses a table you do not own (PostgreSQL would silently do nothing), and never offers `VACUUM FULL` or anything that blocks reads and writes. Every run is in the change log.

<table><tr>
<td align="center"><img src="docs/screenshots/100-maintenance-list.png" width="230"><br><sub><b>Needs attention</b></sub></td>
<td align="center"><img src="docs/screenshots/101-maintenance-check.png" width="230"><br><sub><b>Check first</b></sub></td>
<td align="center"><img src="docs/screenshots/102-maintenance-done.png" width="230"><br><sub><b>Confirmed</b></sub></td>
</tr></table>

### Access rules (PostgreSQL, Tools > Access rules)

The server's `pg_hba.conf` rules **in order** (the first match wins), with what is wrong with them: a rule the server ignores (with its own reason), **a rule that can never be used because an earlier one already decides every connection it would match**, trust from the network, clear-text `password`, deprecated `md5`, no SSL, and rules open to every address. **Try a connection** takes a type, user, database and address and says which line decides and what it means; it is exact for what it can decide and says "cannot tell" for group membership, files, host names and `samehost` rather than guessing. Read-only. Only a superuser may read `pg_hba_file_rules` by default; the screen says what to grant otherwise.

<table><tr>
<td align="center"><img src="docs/screenshots/98-access-findings.png" width="230"><br><sub><b>What is wrong</b></sub></td>
<td align="center"><img src="docs/screenshots/99-access-rules.png" width="230"><br><sub><b>The rules in order</b></sub></td>
</tr></table>

### Connections (Tools > Connections)

Who is using the connections, **grouped by user, application, client address or database**: how many each, a bar of active / idle / idle in a transaction, and how long the oldest idle transaction has been idle (it holds locks and stops vacuum). A group opens to its sessions and from there to the session screen. A line says how many of the server's connections are in use, which group holds the most, and which sessions are stuck in a transaction. A PostgreSQL user without `pg_monitor` sees only its own sessions: the screen says so instead of showing a total that is too low.

<table><tr>
<td align="center"><img src="docs/screenshots/96-connections-users.png" width="230"><br><sub><b>By user</b></sub></td>
<td align="center"><img src="docs/screenshots/97-connections-apps.png" width="230"><br><sub><b>By application</b></sub></td>
</tr></table>

### Configuration and drift (PostgreSQL, Tools > Configuration)

Every setting of the server, read-only: **Changed** from the default (the default view), **Restart pending**, or **All**, with a search. A setting's page says what it is, its value and default **as `postgresql.conf` writes them** (`128MB`, `5min`), what it takes to change it (restart, reload, new connections), its allowed range, and where it comes from. **Compare with another database…** lists what differs between two saved PostgreSQL databases (primary and standby, staging and production): the same value spelled differently is not a difference, paths and ports that differ by design are left out, and by default only settings changed on at least one side are shown, so two versions' defaults do not look like drift. Connection strings and commands that can hold secrets (`archive_command`, `primary_conninfo` ...) are hidden until you ask with Face ID and are never in a comparison.

<table><tr>
<td align="center"><img src="docs/screenshots/93-config-changed.png" width="230"><br><sub><b>Changed</b><br>from the default</sub></td>
<td align="center"><img src="docs/screenshots/94-config-detail.png" width="230"><br><sub><b>One setting</b></sub></td>
<td align="center"><img src="docs/screenshots/95-config-compare.png" width="230"><br><sub><b>Compare</b><br>two servers</sub></td>
</tr></table>

### Change log (Settings > Change log, Tools > Change log)

A record, on this phone only, of every change the app made to a database: ended or cancelled sessions, user and permission changes, storage changes. Each entry has the time, the database, the **exact SQL as it was shown to you**, and whether it worked. A password is never in it (it shows `PASSWORD '********'`), nor the text of any query. Dry runs and changes the app refused before sending are not recorded. It is kept for a year (at most 1,000 entries), not in backups, and never sent anywhere; you can share what is shown as text. Clearing it needs Face ID. It cannot know about changes made some other way.

<table><tr>
<td align="center"><img src="docs/screenshots/91-change-log.png" width="230"><br><sub><b>The log</b></sub></td>
<td align="center"><img src="docs/screenshots/92-change-entry.png" width="230"><br><sub><b>One entry</b><br>the SQL that was sent</sub></td>
</tr></table>

### Disk-full forecast (PostgreSQL, Tools > History)

The **Space** card at the top of History shows the total size of the databases over the last days, how fast it grows, and when the space you set aside for them runs out. Tell it how much space the databases may use in the database form (**Alert limits > Space for the databases**): the forecast is about that figure, because the size of the databases is not the size of the disk (WAL, logs and other programs use it too). It gives a **range of days, never a date**, ignores a one-off load or purge, and says so when it has too little data. When the space will run out sooner than your warning days (14 by default, critical 3), the status dot and the alerts say so. The sizes are kept for 60 days on the phone only.

<table><tr>
<td align="center"><img src="docs/screenshots/89-space-forecast.png" width="230"><br><sub><b>Space</b><br>pace and forecast</sub></td>
<td align="center"><img src="docs/screenshots/90-space-home.png" width="230"><br><sub><b>On the home list</b><br>the dot turns orange</sub></td>
</tr></table>

### Users and permissions (PostgreSQL, Tools > Users)

Switch on **Allow managing users and permissions** in the database form (it is off by default, and an imported database never arrives with it on). Then **Tools > Users** lists the roles, shows what one can do now (database, schemas, how many tables it can read and write, counting what it gets through PUBLIC and through its roles), and offers: **create a user** (or a role that cannot log in, to group privileges), **grant or revoke** privileges on the database, a schema or all tables of a schema, **add to or remove from a role**, **a new password**, and **stop or allow login**.
Every change shows the exact SQL first (the password as `********`), asks you to type the user's name, asks for Face ID, and runs **in one transaction**: everything or nothing. A **dry run** checks it and rolls it back. **The password is turned into a SCRAM-SHA-256 verifier on the phone**, so the server, its log and `pg_stat_statements` never see it; a generated one is shown once and not kept. After the change the app reads the result back and says so if it is not what you asked for (for example a revoke that PUBLIC still allows).
What it will not do: drop anything; create a superuser or a user with special attributes; change a superuser, a user who manages users, a `pg_*` role or the user the phone connects as; hand out a role that leads to a superuser or to the server's files. A grant on all tables covers the tables that exist now, not later ones. Use a login that is allowed to do this (for example one with `CREATEROLE`), not necessarily a superuser.

<table><tr>
<td align="center"><img src="docs/screenshots/85-users-preview.png" width="230"><br><sub><b>The exact SQL</b><br>password hidden, name to confirm</sub></td>
<td align="center"><img src="docs/screenshots/86-users-created.png" width="230"><br><sub><b>Created</b><br>the password is shown once</sub></td>
<td align="center"><img src="docs/screenshots/87-users-granted.png" width="230"><br><sub><b>Read back</b><br>what is true now</sub></td>
</tr></table>

### Risks and alert limits (PostgreSQL)

**Tools > Risks** looks for the failures that do not hurt today and stop a database later: an **invalid index** (a failed `CREATE INDEX CONCURRENTLY`; one that is still being built is not counted), a **sequence close to running out** (a `smallint` or `integer` key), a **replication slot keeping WAL** until the disk fills, and a **standby that has fallen behind**. Every check is listed with what it found, also when all is well, and "not checked" means the user may not read it. The same checks feed the status dot and the alerts.
In the database form, **Alert limits** sets, per database, the connection, idle-transaction, lock-wait, transaction-ID age, standby lag, sequence and slot limits that turn the dot orange or red. A database meant to run at 95 % connections, or a standby allowed to be minutes behind, can have its own limits instead of being red all day. The defaults are what the app always used; limits are not included in an export.

<table><tr>
<td align="center"><img src="docs/screenshots/81-risks.png" width="230"><br><sub><b>Risks</b><br>a sequence at 97 %, an invalid index</sub></td>
<td align="center"><img src="docs/screenshots/82-alert-limits.png" width="230"><br><sub><b>Alert limits</b><br>per database</sub></td>
</tr></table>

### Move databases to another phone (Settings > Move to another phone)

**Export** makes one encrypted file (`MobileDBA-<date>.mobiledba`) with the databases you choose, protected by a passphrase you type twice (at least 10 characters, never stored: if it is lost the file cannot be opened).
**Passwords and SSH keys are left out unless you tick "Include passwords and SSH keys"** (and the screen warns you: anyone with the file and the passphrase can log in as you). Face ID is asked first.
Send the file by AirDrop or Files. On the other phone, **Import** (or just open the file) asks for the passphrase, **shows what will be added, skipped (already there) and invalid, and saves nothing until you confirm**.
Imported databases are always new entries: they never overwrite what is on that phone. Without passwords, open each one and enter its password. The host keys you trusted are not carried over.
The encryption is AES-256-GCM with a key from PBKDF2-HMAC-SHA256 (600,000 rounds); changing any part of the file makes it unreadable. A file from outside is treated as untrusted (size, count and every field are checked).

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/78-export-ready.png" width="230"><br><sub><b>Export</b><br>passwords off by default; the file is ready to share</sub></td>
    <td align="center"><img src="docs/screenshots/79-import-preview.png" width="230"><br><sub><b>Import preview</b><br>nothing is saved until you confirm</sub></td>
    <td align="center"><img src="docs/screenshots/80-import-working.png" width="230"><br><sub><b>After the import</b><br>connects with the password from the file</sub></td>
  </tr>
</table>

### Read-only queries (Tools > Query, PostgreSQL)

Off by default: switch on **Allow read-only queries** for a database in its form. Then Tools > Query (Face ID each time the screen opens) runs one statement at a time: `SELECT`, `WITH`, `VALUES`,
`TABLE`, `SHOW` or `EXPLAIN`. The result is a grid (tap a cell for the whole value), capped at 200 rows (up to 1,000) with a notice when there is more, stopped after 15 seconds (up to 60), kept in memory only and gone when you leave.
**Snippets** save the SQL text (never a result), up to 50.

Three layers keep it reading: the phone refuses anything that is not one plain read (a second statement, `INSERT / UPDATE / DELETE / MERGE`, `SELECT INTO`, `FOR UPDATE`, `EXPLAIN ANALYZE`, and functions such as
`pg_terminate_backend` or `set_config`); the statement then runs inside `BEGIN READ ONLY`, so **PostgreSQL itself refuses a write**, even from a function the phone cannot recognise, and the transaction is always
rolled back; and a statement timeout, a lock timeout and the row cap bound what it can do. **How this ran** shows the exact statements sent.

**It is not a security boundary against the database user's own rights.** A deny list of functions cannot be complete, so connect with a read-only role (for example one that is only a member of `pg_read_all_data`).
Not available for Oracle yet.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/76-query-result.png" width="230"><br><sub><b>Result</b><br>values of every type as text, NULL marked</sub></td>
    <td align="center"><img src="docs/screenshots/77-query-refused.png" width="230"><br><sub><b>A write is refused</b><br>with the reason, nothing is sent</sub></td>
  </tr>
</table>

### History (Tools > History)

The last 24 hours of **connections** (with the limit), **cache hit ratio** and **sessions waiting**, as small charts with a plain sentence about each ("Rising: 7 earlier, 15 now.").
It is filled by the app itself: when the home list refreshes, while the History screen is open, and when iOS runs the alert check, so while the app was closed there are **gaps, drawn as gaps**.
The cache hit ratio is worked out from the change between two samples, and a point is left out when the server restarted, when there was too little traffic, or after a long gap, rather than guessing.
Only numbers are stored, in a file inside the app, not in backups and never sent anywhere. **Settings > History** switches it off (which also forgets it), shows the size and clears it.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/75-history.png" width="230"><br><sub><b>History</b><br>connections rising toward the limit, cache hit ratio</sub></td>
  </tr>
</table>

### Job progress (Tools > Job progress)

How far the long jobs have got, live (it reloads every 4 seconds while the screen is open, and only then). PostgreSQL: VACUUM and autovacuum, ANALYZE, CLUSTER / VACUUM FULL, CREATE INDEX / REINDEX,
base backups and COPY, from the `pg_stat_progress_*` views. Oracle: the operations in `v$session_longops`. Each shows the table, the step, blocks or bytes done of the total, how long it has run,
and a bar. A job that goes through several steps (a vacuum scans the heap, then the indexes, then the heap again) shows the **current step's** bar, marked "this step"; **time left appears only for jobs
that move at a steady pace** (a base backup, a COPY with a known size). A job whose total is unknown shows a spinner, never an invented percentage. To see other users' jobs the PostgreSQL user needs `pg_monitor`.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/74-job-progress.png" width="230"><br><sub><b>Job progress</b><br>a backup, a copy, a vacuum and an index build at once</sub></td>
  </tr>
</table>

### Home-screen widget

Touch and hold the home screen, tap **+**, choose **MobileDBA**: a small or medium widget with the status dots of all your databases, worst first ("+3 more" when there are more than fit).
**Edit Widget** picks one group instead of all. It always says when it was checked ("Checked 10 min ago"): the widget cannot connect to a database itself and holds no password, it only
shows what the app last found (when you open the app, or when iOS gives it background time for alerts). The shared file has names, groups and levels only.
A home-screen widget can be seen without Face ID: **Settings > Widget > Show database names** off shows "Database 1, 2 ..." instead.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/70-widget-medium.png" width="290"><br><sub><b>Medium</b></sub></td>
    <td align="center"><img src="docs/screenshots/71-widget-small-dark.png" width="150"><br><sub><b>Small, dark</b></sub></td>
    <td align="center"><img src="docs/screenshots/72-widget-group.png" width="150"><br><sub><b>One group</b></sub></td>
    <td align="center"><img src="docs/screenshots/73-widget-names-hidden.png" width="290"><br><sub><b>Names hidden</b></sub></td>
  </tr>
</table>

The widget needs the **App Group** capability (`group.az.postgresql.mobiledba`) to share that file with the app, and **a free Personal Team Apple ID cannot register it** (checked: the build is
refused with "provisioning profile doesn't match the application-groups entitlement"). So `scripts/run_on_device.sh` builds the app *without* the widget by default, and the Widget
section in Settings is hidden; with a paid Apple Developer team add `--widget` (and `scripts/generate_project.sh` without `--no-widget` is what Xcode and the tests use).

### Alerts (Settings > Alerts)

Off until you turn it on (iOS then asks for permission to send notifications). The app asks iOS for background time and, when it gets it, checks every saved database the way the home list does.
You get **one** notification when a database turns *critical* (for example connections at 90 % of the limit), and another only after it has been out of critical. *Also when a database cannot be reached*
is separate and fires only after two failed checks in a row. The notification shows the database name and the level, never SQL or data. **Check now** runs the same check at once.

**Quiet hours** (Settings > Alerts) silence the notifications in a daily window, 22:00 to 07:00 unless you change it. Nothing is lost: a database that is still critical or unreachable when the window ends is reported at the first check after it, and one that cured itself overnight is not reported at all. "Check now" ignores quiet hours, and there is no "except critical" exception.

**Snooze.** An alert has two buttons that do not open the app: **Snooze 1 hour** and **Snooze until tomorrow** (08:00). The database is silenced, not forgotten: if it is still critical or down when the snooze ends it is reported at the first check after that. Settings > Alerts lists what is snoozed (with End) and can snooze a database without waiting for an alert. "Check now" keeps a snooze too.

This is best effort, not monitoring: iOS decides when the app runs (about every 15 minutes at the soonest, often much less), and not at all with Background App Refresh or notifications off or in Low Power Mode.
To read passwords in the background the app stores the database passwords as "after first unlock" while alerts are on (a weaker Keychain setting); turning alerts off puts it back.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/68-alerts-settings.png" width="230"><br><sub><b>Settings > Alerts</b><br>a banner: database name and level only</sub></td>
    <td align="center"><img src="docs/screenshots/69-alerts-critical-sent.png" width="230"><br><sub><b>Critical alert sent</b><br>a PostgreSQL at its connection limit</sub></td>
  </tr>
</table>

### SSH terminal (the SSH tab)

In the database form, **SSH terminal (optional)** takes an SSH host (empty means the database host), port (22), user name and password. The password is kept in the iPhone Keychain
under its own item, never in the settings file, and is removed with the database or when SSH is switched off. **Test SSH login** logs in, runs `true`, and shows the server's key fingerprint.

A database with SSH switched on gets an **SSH** tab beside All / Long / Blocking / Tree. It opens a real terminal (colours, `top`, `vi`, an Esc / Ctrl / Tab / arrows bar,
resizing with the keyboard) and stays connected while you look at the other tabs; **Disconnect** ends it.

- **Host key, trust on first use.** The first time, the server's `SHA256:` fingerprint is shown and you choose *Trust and connect*; it is remembered per host and port. If the key
  ever differs, the connection is **refused before any password is sent**, with a warning, until you press *Forget the old key*. Without this a password login can be intercepted.
- **Face ID** is asked before every session.
- **One login attempt** per connection (no retry loop against the server). The server's key must be
  ed25519 or ECDSA (the library has no RSA host keys and no keyboard-interactive login).
- A shell can do anything its user can. Use a limited account, not root.

**Key login.** Choose **Private key** instead of Password. *Generate a new Ed25519 key* makes the key on the phone (it is never shown); copy the public line it displays
into `~/.ssh/authorized_keys` of that user on the server, then press **Test SSH login**. To use an existing key, copy the whole OpenSSH private key file and use
*Paste a private key from the clipboard*. The private key sits in its own Keychain item (this device only) and leaves the phone never: the server only receives a signature.
Ed25519 and ECDSA keys work. Keys protected by a passphrase and RSA keys are refused with an explanation (strip the passphrase with `ssh-keygen -p`, or generate a key here).

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/66-ssh-key-generated.png" width="230"><br><sub><b>Generated key</b><br>public half and fingerprint to copy to the server</sub></td>
    <td align="center"><img src="docs/screenshots/67-ssh-key-login-ok.png" width="230"><br><sub><b>Key login works</b><br>no password involved</sub></td>
  </tr>
</table>

Left out: jump hosts, tunnelling the database connection, file transfer.

Checked against a real OpenSSH server (Alpine, in Docker): login and command, an interactive shell with a window resize reaching the server, a wrong password, a rejected key, a changed key, a dead port, and the app's UI
end to end (typing into the terminal created a file on the server). To run those yourself: `TEST_RUNNER_SSH_HOST/PORT/USER/PASSWORD/FINGERPRINT` for `SSHTests`, and `TEST_RUNNER_SSH_KEY_FILE` + `SSH_KEY_FINGERPRINT` for `SSHKeyTests` (a server that accepts that key).

### Lock tree

Blocking chains as a nested tree: the root blocker, who it blocks, who waits on those. The root is the session you would terminate.

### PostgreSQL health (heart icon in a PostgreSQL database's toolbar)

Starts with **what needs attention, worst first**, then the figures: server (version, role, uptime, autovacuum, WAL on disk), connections by state with a
bar against `max_connections`, transaction ID age of the oldest databases, open and prepared transactions, the tables with the most dead rows, cache hit,
deadlocks, and a link to Replication. It never changes anything: it will not run a vacuum, roll back a prepared transaction or drop a slot.
The checks behind the dot on the databases list are part of it; the screen adds the slower ones. Every rule is a fixed, unit-tested threshold:

| Check | Warning | Critical |
|---|---|---|
| Connections | >= 80 % of `max_connections` | >= 90 % |
| Idle in transaction (the oldest session) | 5 min | 30 min |
| Blocked sessions (the longest wait) | 30 s | 5 min |
| Transaction ID age (the oldest database) | 1,000 million | 1,500 million (wraparound is near 2,100 million) |
| Oldest open transaction | 1 h | 6 h |
| Prepared transactions left open | 1 h | 24 h |
| Dead rows in a table | >= 20 % and >= 10,000 rows | >= 50 % and >= 100,000 rows |
| Cache hit (with at least 100,000 block requests) | < 90 % | |
| Autovacuum switched off | yes | |
| WAL archiver | | failing (the last failure is newer than the last success) |
| Replication | the Replication screen's own severity: inactive slot, standby lag, replay paused ... | |

Without `pg_monitor` (or `pg_read_all_stats`) PostgreSQL hides other users' sessions and the WAL directory, so the session figures are lower and "WAL on disk"
is left out; the screen says so and still works. Verified against PostgreSQL 18, including a server with autovacuum off, a failing archiver, a half-dead table,
an orphaned prepared transaction and an inactive replication slot. Not verifiable here: transaction ID age near wraparound (the rule is unit-tested).

### PostgreSQL storage (Health > Storage)

The biggest databases, the biggest tables of the database you are connected to (table, indexes and TOAST), tables that need a vacuum (a real share of dead rows, with the last vacuum time),
and indexes that were never scanned (not unique, not a primary key, at least 1 MiB), with the space they take. Read-only, nothing is ever dropped from the app. "Unused" only means unused since the statistics were last reset; the
screen says how long that has been. Bloat is shown as the share of dead rows, not as a byte estimate. Needs no more than normal `pg_stat_*` access (other users' tables show less without `pg_read_all_stats`).

### Oracle health (heart icon in an Oracle database's toolbar)

An overview that starts with **what needs attention, worst first**, then the instance (status, open mode, role, archive log mode, uptime),
the limits, and links to four more checks. Every rule is a fixed, unit-tested threshold:

| Check | Warning | Critical |
|---|---|---|
| Instance / database state | | not OPEN, or only mounted |
| Sessions, processes | >= 80 % of the limit | >= 90 % |
| Recovery area (reclaimable space counts as free) | >= 85 % | >= 95 % (archiving stops at 100 %: ORA-19809, then ORA-00257) |
| Archive destination | | any destination in ERROR (the archiver is failing now) |
| Archive log mode off on a primary | yes | |
| Last successful RMAN backup | older than 2 days, or none recorded | older than 7 days |

- **Alert log errors**: ORA- and TNS- messages of the last hour, 24 hours or 7 days, newest first. Internal errors (ORA-00600, ORA-07445) and
  a full recovery area are marked critical. Connected to a **pluggable database** you only see that PDB's own messages; instance-wide
  errors (storage, archiving, crashes) are logged for the container database, so the screen says so and you connect to the root service
  to see them.
- **RMAN backups**: the latest 30 jobs with status, type, start, duration and size (failed jobs red). Backups made with other tools do not show.
- **Long operations**: what `v$session_longops` is tracking and that made progress in the last 5 minutes, with a progress bar and an estimate.
- **Accounts**: locked, expired (and in grace) accounts and passwords expiring within 7 days, Oracle-maintained users left out. It never
  changes an account: a locked one shows `ALTER USER "X" ACCOUNT UNLOCK;` to copy and run where you administer the database.
- **Wait events** (chart icon) now works for Oracle too, sampled from `v$session` by wait class: row-lock waits show as *Application*.

Privileges: `SELECT_CATALOG_ROLE` covers all of it **except the alert log**, which needs `GRANT SELECT ON sys.v_$diag_alert_ext` (the view
is granted to `DBA` only). Limits in a pluggable database: `v$resource_limit` is empty there, so sessions and processes are counted from
`v$session` / `v$process` against the instance parameters, and the screen says so. All of this is read-only. Verified against Oracle Free
23ai, including a real archiver failure (ORA-19809 / ORA-00257), row-lock waits, locked/expired accounts and a registered long operation.
The slim test image has no RMAN, so non-empty backup jobs are checked through the row mapping only, not against real RMAN output.

### Data Guard and ASM (Oracle: Health > Data Guard and ASM)

ASM disk groups with used and **usable** space (after mirroring and the reserve to rebuild a failed disk), offline disks and dismounted groups; and Data Guard: role, protection mode, switchover status, transport and apply lag, archive gaps,
log-shipping errors, and whether the managed recovery process is running on a standby. Thresholds: a lag of 5 minutes warns and 1 hour is critical; under 20 % usable ASM space warns and under 10 % is critical; negative usable space
(no room to rebuild after a disk failure) is critical. A stand-alone database says so instead of showing empty tables. Needs `SELECT_CATALOG_ROLE`; missing grants are named on the screen.
Verified on Oracle Free 23ai (a stand-alone database: no ASM, PRIMARY, no standby). The ASM and lag rules are unit-tested with made-up values; there was no real ASM or standby to test them on.

### Execution plans (Top SQL > a statement, or a PostgreSQL session > Show execution plan)

PostgreSQL: `EXPLAIN` of the statement, **never `ANALYZE`**, so it is not run. Only one statement is accepted, and only SELECT / INSERT / UPDATE / DELETE / MERGE / WITH; it runs inside a read-only transaction that is rolled back. Statements with
parameters (`$1`, as pg_stat_statements stores them) are explained with `GENERIC_PLAN`, which needs PostgreSQL 16 or newer; the screen says so on older servers. Oracle: `DBMS_XPLAN.DISPLAY_CURSOR` for the statement's SQL_ID, which only works while the cursor is in
the shared pool (the screen says when it has aged out); needs `SELECT_CATALOG_ROLE`. Sequential or full table scans, Cartesian joins and nested loops over scans are called out above the plan text. The plan can be copied.
Verified on PostgreSQL 18 (a plain statement, a parameterised one, `DELETE` and `UPDATE` explained with the rows untouched, a refused second statement) and Oracle Free 23ai (a cached cursor, an unknown SQL_ID, an injection attempt in the SQL_ID).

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

### Bulk actions (end many sessions by a rule)

Tools > **Bulk actions** (only shown for a database with "Allow cancel / terminate sessions" turned on). Choose a rule: *idle in transaction* (PostgreSQL),
*idle*, or *running a query*; how many minutes old; optionally one user; and a limit (default 10, at most 50). **Preview** lists the exact sessions (oldest first) and
the exact SQL, which you can copy. Then type the number of sessions, confirm the dialog (it shows the SQL again) and pass Face ID. Just before the kill the session
list is read again and only sessions that still match are touched; the result is shown per session. A **Dry run** changes nothing.
Only user sessions are ever listed; background processes are never touched. On Oracle there is no per-query cancel, so every rule ends the session.
Verified on PostgreSQL 18; Oracle is unit-tested only.

![Bulk preview](docs/screenshots/56-bulk-preview.png) ![Bulk confirm](docs/screenshots/57-bulk-confirm.png) ![Bulk result](docs/screenshots/58-bulk-result.png)

### Tools added later (F44–F70)

Everything below is read-only unless it says otherwise; where a fix is suggested, the statement is **shown to copy and never run** from the phone. Each line has its full notes in [FEATURES.md](FEATURES.md).
The tools are grouped on the **Tools** sheet (Monitor, Performance, Storage and vacuum, Replication and backups, Users and security, Run), which has a search field and remembers the last four used.

- **F44**: Query changes (PostgreSQL): a few snapshots of pg_stat_statements are kept on the phone; compare the workload with 3 h / 12 h / 24 h / 7 d ago: statements that got slower, new expensive ones, where the time went
- **F45**: Table detail (PostgreSQL): tap a table in Storage for its columns, indexes, constraints, size split, use (scans, writes, dead rows, vacuum, analyze) and what to look at
- **F46**: Users (PostgreSQL): default privileges for tables made later, and a safe drop-user (only a user that owns nothing and holds nothing, typed words plus Face ID)
- **F47**: Backups (PostgreSQL, needs SSH): reads pgBackRest over SSH and flags an old or failed backup, no full backup, no WAL archive, archive behind, stanza in error
- **F48**: Saved SSH commands: a list of one-line commands for the terminal, put in without Enter or run after a confirmation, starters for a database server
- **F49**: What holds vacuum back (PostgreSQL): old open transactions, prepared transactions, replication slots and standby feedback that keep dead rows alive and block freezing
- **F50**: Bloat estimate (PostgreSQL): the tables with the most empty space, estimated from the statistics (nothing scanned), with the way to give it back
- **F51**: Logical replication (PostgreSQL): publications, subscriptions (worker, tables ready, errors, silence) and logical slots, with what needs attention
- **F52**: Databases (PostgreSQL): every database of the server side by side (size, connections, cache hit, rollbacks, temp files, deadlocks, checksum failures, unlogged tables, connection limits, multixact age, long open transactions, dead rows far behind, an out-of-support version, a missing synchronous standby, logical replication subscriptions, transaction ID age) with what stands out
- **F53**: Security check (PostgreSQL): login superusers, MD5 and missing passwords, SSL, who may create in schema public, SECURITY DEFINER functions without a search_path, untrusted languages, roles that reach the server files
- **F54**: Partitions (PostgreSQL): partitioned tables, and a warning when a date-range table is about to run out of partitions or has rows in its DEFAULT partition
- **F55**: Tools by purpose: one Tools sheet grouped (Monitor, Performance, Storage and vacuum, Replication and backups, Users and security, Run) with the last four used on top and a search
- **F56**: Foreign keys without an index (PostgreSQL, in Tools > Indexes): the referencing columns no index leads with, with the CREATE INDEX CONCURRENTLY statement to copy
- **F57**: Sequences (PostgreSQL): every sequence measured against the column it feeds (a bigint sequence on an integer column fails at 2,147,483,647), with the widening statements to copy
- **F58**: I/O (PostgreSQL 16+): who does the reads and writes (pg_stat_io), and whether client backends write dirty buffers or fsync themselves
- **F59**: Configuration advice (PostgreSQL, in Tools > Configuration): settings that put data at risk, blind you to problems or were never tuned, each with the statement to copy
- **F60**: Database report (PostgreSQL): every read-only check in one run, shown as each finishes, shared as Markdown for a handover or a ticket
- **F61**: Partitions in the status dot and the alerts (PostgreSQL): a date-range table about to run out of partitions is a finding like any other, from one cheap query
- **F62**: Orphaned prepared transactions in Risks, the status dot and the alerts (PostgreSQL): a prepared transaction waiting over an hour is a warning, over a day critical
- **F63**: Configuration history (PostgreSQL, in Tools > Configuration): what changed in the settings between two looks, remembered on the phone
- **F64**: Server resources over SSH (PostgreSQL, needs SSH): disk space per filesystem with the data directory marked, load against cores, memory and swap, uptime, and what needs attention
- **F65**: Tables with autovacuum switched off in Risks, the status dot and the alerts (PostgreSQL), including toast.autovacuum_enabled
- **F66**: Planner statistics (PostgreSQL): big tables never analyzed or changed a lot since the last analyze, with the ANALYZE statement to copy; also in the database report
- **F67**: Passwords about to expire (or just expired) in Risks, the status dot and the alerts (PostgreSQL): login roles with VALID UNTIL within 14 days or in the last 30
- **F68**: Deadlocks in the status dot (PostgreSQL): the deadlock counter is sampled with the history, and deadlocks in the last 24 hours become a finding
- **F69**: Standby state in Risks, the status dot and the alerts (PostgreSQL): WAL replay paused, or a standby with a primary configured that is not streaming
- **F70**: WAL archive backlog in Risks, the status dot and the alerts (PostgreSQL): how many WAL segments are written but not yet archived
- **F72**: Triggers switched off (foreign key checks included) and constraints added `NOT VALID` and never validated, in Risks, the status dot and the alerts (PostgreSQL); verified on PostgreSQL 15 and 17
- **F73**: Tables without a primary key in Tools > Indexes (PostgreSQL): big tables with no key and no replica identity, and whether a publication makes UPDATE and DELETE fail; verified on PostgreSQL 15 and 17
- **F74**: Data checksum failures in Risks, the status dot and the alerts (PostgreSQL): pages that failed their checksum, per database, critical; verified on PostgreSQL 15 and 17 with a deliberately damaged page
- **F75**: Unlogged tables with data in Risks, the status dot and the alerts (PostgreSQL): they come back empty after a crash and are not on standbys; verified on PostgreSQL 15 and 17
- **F76**: Roles and databases near their own `CONNECTION LIMIT` in Risks, the status dot and the alerts (PostgreSQL): connections refused while the server has room; verified on PostgreSQL 15 and 17
- **F77**: Multixact ID age in Risks, the status dot and the alerts (PostgreSQL): the second wraparound counter, with the same limits as the transaction ID age; verified on PostgreSQL 15 and 17 (a really aged server could not be tested)
- **F78**: Long open transactions in Risks, the status dot and the alerts (PostgreSQL): the oldest client transaction in any state (1 hour a warning, 6 hours critical); verified on PostgreSQL 15 and 17
- **F79**: Tables far behind on vacuum in Risks, the status dot and the alerts (PostgreSQL): 100,000+ dead rows and 5 times the autovacuum point; verified on PostgreSQL 15 and 17
- **F80**: Out-of-support PostgreSQL version in Risks, the status dot and the alerts (a major version past its last-release date: warning, critical after a year); the date table is built in and must be extended with each new major version; verified on PostgreSQL 15 and 17
- **F81**: Missing synchronous standby in Risks, the status dot and the alerts (PostgreSQL): synchronous replication is set but no standby is in sync, so every commit waits (critical); verified on PostgreSQL 15 and 17
- **F82**: Logical replication subscriptions in Risks, the status dot and the alerts (PostgreSQL): disabled, no apply worker, errors, tables not ready, silence from the publisher; verified on PostgreSQL 15 and 17
- **F83**: Users and permissions for Oracle (Tools > Users, off by default): create a user, lock or unlock, change a password, grant and revoke system privileges, roles and object privileges. The SQL is shown first, Face ID and a typed confirmation are required, and there is a change log. Oracle commits each statement at once, so there is no dry run or rollback; DROP USER, SYS / SYSTEM, the connecting user and DBA / ANY grants are refused.

The checks that matter most (risks, passwords about to expire, prepared transactions, autovacuum switched off, standby state, WAL archive backlog, switched-off triggers, unvalidated constraints, checksum failures, deadlocks, partitions running out) also feed the **status dot, the widget and the notifications**. The **Database report** runs every check in one go and shares the result as Markdown.

- **F84**: Undo usage (Oracle, Tools > Undo usage): the undo (rollback segment) each session's open transaction holds, biggest first, with the session id (`sid,serial#`), user, program, how long it has been open and the SQL_ID, the undo per rollback segment, and a warning for a transaction holding 1 GiB or more or an idle session that kept one open for an hour. Read-only; needs `SELECT_CATALOG_ROLE`

- **F85**: Server load (both engines, Tools > Server load): CPU, I/O, sessions and the work being done, live every 5 seconds while the screen is open, with a small chart per figure and a Needs attention list. Oracle: host CPU, CPU waiting for I/O, database CPU (cores busy), load average, average active sessions, sessions on CPU or waiting (I/O, locks, other), disk reads and writes, requests, read latency, redo, cache hit, transactions, executions, logical reads. PostgreSQL: sessions on CPU or waiting, connections used, disk reads, cache hit, temp files, WAL, I/O wait time (with `track_io_timing`), transactions, rollbacks, rows returned and written. PostgreSQL cannot see the host's CPU, so it counts the sessions that are on CPU; the host's own load is in Tools > Server resources (over SSH). Read-only; Oracle needs `SELECT_CATALOG_ROLE`

- **F86**: Waits by session (both engines, Tools > Waits by session): the Wait events screen adds the active sessions up; this keeps them apart. The database is looked at every 200 ms for 1, 3 or 5 seconds and, for each active session, the wait events are counted (a running session that is not waiting counts as CPU), with its user, application or program, SQL and the session that blocks it. Sessions that spend most of the window on a lock, or nearly all of it on disk reads, are listed under Needs attention. Read-only; the Oracle id is sid,serial# like on the session screens.

- **F87**: Top SQL by CPU (both engines, Tools > Performance > Top SQL by CPU): the statements that used the most CPU, each with its share of all recorded CPU, calls and CPU per call, and a "mostly waiting" mark when little of its time was CPU; one that uses 30% (60%) or more of the CPU is listed under Needs attention. Above it, "On CPU right now": the sessions that were running, not waiting, in most of 5 snapshots, with their SQL. Oracle reads the real CPU time from v$sqlstats (statements of SYS, SYSTEM and the other built-in schemas are left out, as in Top SQL). PostgreSQL has no CPU time in pg_stat_statements, so it is estimated as execution time minus the time reading and writing data files (track_io_timing; when it is off the screen says the figure is the whole execution time). The estimate still contains lock and other waits.

- **F88**: Top SQL by I/O (both engines, Tools > Performance > Top SQL by I/O): the statements that moved the most data, with bytes read, written and (PostgreSQL) spilled to temporary files, cache hit, share of all recorded I/O, bytes per call and the time spent waiting for the disk. Needs attention lists a statement with 30% (60%) or more of the I/O, a poor cache hit on a big read, and a big spill. Above it, "Waiting on I/O right now": sessions that waited for the disk in most of 5 snapshots. Oracle reads v$sqlstats (anonymous PL/SQL blocks and calls are left out because their I/O repeats that of the statements inside); PostgreSQL multiplies the block counters by the block size, and a "read" is a block that was not in shared_buffers, which the operating system cache may still have served. The wait time needs track_io_timing.

### Themes (Settings > Appearance)

Choose how the app looks: **Calm** (default: light, soft cards, teal accent), **Console** (dark, dense, monospace), **Signal** (dark, bold tiles, the worst database first) or **Classic** (the standard iOS look, follows the phone's light/dark setting).
The choice is stored on the phone. It changes colours, type and how the database list and the session lists are drawn; it does not change what the app does, and Face ID and the confirmations before ending a session are the same in every theme.
Other screens (Health, Top SQL, logs) take the theme's light/dark setting, accent colour and, for Console, the monospace type, but keep their layout. Designs: [DESIGN_VARIANTS.md](DESIGN_VARIANTS.md).

| Settings | Calm | Console | Signal |
|---|---|---|---|
| ![](docs/screenshots/59-theme-settings.png) | ![](docs/screenshots/60-theme-calm-home.png) | ![](docs/screenshots/61-theme-console-home.png) | ![](docs/screenshots/62-theme-signal-home.png) |

![Calm sessions](docs/screenshots/63-theme-calm-sessions.png) ![Console sessions](docs/screenshots/64-theme-console-sessions.png) ![Signal sessions](docs/screenshots/65-theme-signal-sessions.png)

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
| Direct drivers against REAL servers | the same `xcodebuild test`, with `TEST_RUNNER_DIRECT_PG_HOST/PORT/DB/USER/PASSWORD` and/or `TEST_RUNNER_DIRECT_ORA_HOST/PORT/SERVICE/USER/PASSWORD` (plus `..._LOW_USER/LOW_PASSWORD`, `..._ORA_SYS_PASSWORD` for the SYSDBA test, and `..._ORA_SCRATCH_TS` / `..._ORA_BIGFILE_TS`: a SMALLFILE and a BIGFILE scratch tablespace the tablespace tests grow, and `..._ORA_EXPECT_FRA` / `..._EXPECT_ACCOUNT_PROBLEMS` / `..._EXPECT_LOCK_TABLE` / `..._EXPECT_ALERT_ERRORS`, which switch on the health tests that need a recovery area, problem accounts, `mdba.t_lock` or alert-log errors in the database); `..._PG_LOGGING` (the PostgreSQL log tests: `logging_collector` on) and `..._ORA_EXPECT_ALERT_LOG` (the Oracle alert log tests); skipped when unset |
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
The Oracle health screens have one too (`testOracleHealthScreens`, as SYS AS SYSDBA with `..._ORA_SYS_PASSWORD`; it checks the overview names a failing archiver when `..._EXPECT_ISSUE` is set).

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
