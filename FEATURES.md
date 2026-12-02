# Feature ideas

One list, built one at a time, top to bottom unless the priority changes. Status: `todo`, `doing`, `done`, `parked` (needs a decision or a server).

Add an idea by appending a row and a section below it; the owner of the idea is noted in the table.

| # | Idea | Engines | Status | From |
|---|---|---|---|---|
| F1 | Session state filter: a combobox to show All / Active / Inactive / Idle in transaction | PG, Oracle | done | Valeh |
| F2 | Database log viewer: `tail -f` style live follow, and search | PG, Oracle | done | Valeh |
| F3 | Session search and sort: by user, program, database, SQL text; sort by duration / state / user | PG, Oracle | done | proposed |
| F4 | Status on the databases list: a health dot per saved database (reachable, worst issue) | PG, Oracle | done | proposed |
| F5 | PostgreSQL health overview: connections vs `max_connections`, transaction ID wraparound age, archiver failures, slot lag, cache hit, longest transaction | PG | done | proposed |
| F6 | PostgreSQL storage: biggest databases and tables, dead tuples / vacuum needs, unused indexes | PG | done | proposed |
| F7 | Oracle Data Guard lag and ASM disk group usage | Oracle | done | proposed |
| F8 | Execution plan for a statement (`DBMS_XPLAN.DISPLAY_CURSOR` by SQL_ID; `EXPLAIN` without running it on PG) | PG, Oracle | done | proposed |
| F9 | Auto-refresh (5 / 10 / 30 s) on the session lists, with a pause switch | PG, Oracle | done | proposed |
| F10 | Share a snapshot: copy sessions or the lock tree as text for a ticket or chat | PG, Oracle | done | proposed |
| F11 | Optional app lock: Face ID when the app opens | both | done | proposed |
| F12 | Azerbaijani and Turkish interface | both | done | proposed |
| F13 | iPad and landscape layout | both | done | proposed |
| F15 | Groups: put saved databases in groups (Production, Staging ...) on the home list, with the group's worst status and folding | both | done | Valeh |
| F16 | SSH terminal: SSH credentials on a database (host, port, user, password) and an SSH tab next to All / Long / Blocking / Tree that opens a terminal on the server | both | done | Valeh |
| F14 | Bulk actions with a script preview, e.g. end every idle-in-transaction session older than N minutes | PG, Oracle | done | proposed |
| F17 | SSH key login (Ed25519 or ECDSA key in the Keychain) as an alternative to the SSH password | both | done | Valeh |
| F18 | Alerts: a local notification when a database turns *critical* (checked on iOS background refresh) | both | done | Valeh |
| F19 | Home-screen widget with the status dots of the saved databases or one group | both | done | Valeh |
| F20 | Progress of long jobs: `pg_stat_progress_*` (vacuum, create index, base backup) and Oracle `v$session_longops` with a bar and time left | PG, Oracle | done | Valeh |
| F21 | History on the phone: keep the last day of connections / cache hit / waits as small charts, so "is it getting worse" has an answer | both | done | Valeh |
| F22 | Read-only query runner: run a `SELECT` in a read-only transaction with a row cap, a timeout and saved snippets | PG | done | Valeh |
| F23 | Move databases between phones: encrypted export / import of the connection list (passwords only if chosen, protected by a passphrase) | both | todo | proposed |
| F24 | Siri Shortcuts: "Is production healthy?" reads the status aloud without opening the app | both | todo | proposed |
| F25 | Native review of the Azerbaijani and Turkish strings, and translate the messages built in code (errors, counts, durations) | both | todo | proposed |
| F26 | Themes: Settings > Appearance lets the user choose Calm (default), Console, Signal or Classic | both | done | Valeh |

## Definition of done (every feature)

1. **Read-only by default.** Anything that changes a database sits behind a per-database switch in its settings, shows the exact SQL first (copyable),
   asks for confirmation, and asks for Face ID. Names and numbers that become SQL are validated.
2. **Pure logic is unit-tested** (thresholds, parsing, filters), with the bad inputs as well as the good ones.
3. **Verified against a real database**, not only mocks: a throwaway PostgreSQL (`initdb`) and the Oracle Free container. What could not be tested says so
   in the README.
4. **A UI test** drives the screen end to end on the Simulator and saves dark-theme screenshots.
5. **README** describes it, with the privileges it needs, and the screenshots are added.
6. Privilege problems produce a message that says which grant is missing, never a raw driver error.

---

## F1. Session state filter

A menu on the session lists to choose which sessions to see.

- **All**: everything.
- **Active**: running something right now (`active`).
- **Inactive**: connected and idle, not inside a transaction (`idle` on PostgreSQL, `INACTIVE` on Oracle).
- **Idle in transaction** (PostgreSQL): holding a transaction open while doing nothing, the usual cause of blocked vacuum and lock pile-ups.

The menu shows a count next to each choice and keeps the choice while the screen is open. It applies to the All and Blocking lists
(Long is already active / idle-in-transaction by definition, and the Tree shows only blocking chains).

## F2. Database log viewer

Read the database's log from the phone, like `tail -n 100 -f`, and search it.

- **PostgreSQL**: the server log files. `pg_ls_logdir()` lists them (newest first) and `pg_read_binary_file()` reads them, so the account needs `pg_monitor`
  (listing) and `pg_read_server_files` (reading), or superuser. If `logging_collector` is off there are no files and the screen says so.
- **Oracle**: the alert log through `v$diag_alert_ext` (every message, not just errors), which needs `SELECT` on `sys.v_$diag_alert_ext`.
- **Last N lines**: 100 by default, 500 or 1000 on request.
- **Follow**: new lines are fetched every 2 seconds and appended; the view stays at the bottom unless you scroll up. Rotation of the file is handled.
- **Search**: filters the lines on screen as you type (case-insensitive, with a match count), and *Search the whole log* looks further back
  (PostgreSQL: backwards through the file in chunks, up to a cap; Oracle: on the server).
- **Levels**: errors and warnings are coloured, and a switch limits the view to them.
- Copy the visible lines.

Out of scope: downloading whole log files, trace files, and the listener log.

---

## F14. Bulk actions (done)

Tools > Bulk actions, only on databases with "Allow cancel / terminate sessions" on. See the Done notes.

---

## F23 to F25: ideas, not started

Each one must still meet the definition of done above (read-only by default, tested against a real database, a UI test, README).

- **F22 Query runner: design (v1, PostgreSQL only).** Oracle is left out of v1 on purpose: no Oracle was available to test a safety feature against, and untested code is not acceptable here.
  *What it is:* Tools > Query, per database, **off by default** ("Allow read-only queries" in the database form), Face ID when the screen opens. One statement at a time; the result lives in memory only and is gone when the screen closes.
  *Three layers, each tested on its own:* (1) **a statement check on the phone**: one statement; it must start with `SELECT`, `WITH`, `VALUES`, `TABLE`, `SHOW` or `EXPLAIN` (never `EXPLAIN ANALYZE`, which runs the statement); words that write or lock (`INSERT UPDATE DELETE MERGE INTO`, `FOR UPDATE / SHARE`) are refused anywhere outside strings, comments and quoted names (so a data-modifying `WITH` cannot get in), and so are functions that act (`pg_terminate_backend`, `pg_cancel_backend`, `set_config`, `nextval`, `pg_advisory_*`, `lo_*`, `dblink*`, `pg_read_file` ...), including when schema-qualified or quoted. (2) **the server enforces it**: the statement runs inside `BEGIN READ ONLY`, which makes PostgreSQL itself refuse any write even if the check were fooled; always rolled back. (3) **limits**: `statement_timeout` (default 15 s, at most 60), `lock_timeout` 3 s, a row cap (default 200, at most 1,000) done by fetching one row more than the cap from a cursor, so a huge table is never read into the phone.
  *What it does NOT do:* it is not a security boundary against the database user's own rights. The real protection is the **role**: connect with a read-only role (`pg_read_all_data`). A read-only transaction does not stop a function that acts outside the transaction, which is why those are on a deny list, and a deny list cannot be complete. The README and the screen say this.
  *Results:* each row is turned into text on the server (`row_to_json`), so every column type shows the same way; a cell is cut at 500 characters on screen (tap it for the whole value, up to 20,000), NULL is shown as NULL, nothing is written to disk. Copying a result is a deliberate button. *Snippets:* named, at most 50, only the SQL text (no results), in a file excluded from backups.
  *Transparency:* a "How this runs" section shows the exact statements sent, like the SQL preview in F14.
- **F23 Export / import.** Encrypted with a passphrase (not sent anywhere), importable by file or AirDrop. Passwords excluded by default.
- **F24 Shortcuts.** Uses the same status check as F4; read-only.
- **F25 Translations.** Needs a native speaker; the machine-written strings are unreviewed today.

---

## Done notes

- **F1**: `SessionFilter.swift`, menu on the All and Blocking lists. Checked on a PostgreSQL with one session in each state (UI test `testSessionStateFilterMenu`).
- **F2**: `LogViewer.swift` (parsing, severity, search, buffer), `PostgresLog.swift`, `OracleLog.swift`, `LogViewerView.swift`. Checked on PostgreSQL 18 (list, tail,
  follow, truncation reset, rotation notice, plain-text search, refused path tricks, both grant hints) and Oracle Free 23ai (tail, follow with a real `KILL SESSION`
  record, case-insensitive search). Left out on purpose: trace files, the listener log, downloading whole files.
- **F3**: `SessionSearch.swift` (query parser, matcher, sort orders, one pipeline with the state filter), search bar and Sort menu on the session lists. Checked on a PostgreSQL with sessions
  from several users, databases and programs, a lock holder and a blocked session (UI test `testSessionSearchAndSort` reads the real on-screen order). The Oracle side is the same
  client-side code, covered by unit tests with Oracle-shaped sessions (upper-case users, `sid,serial#` ids, `inactive`), not by a live Oracle run this time.
  Found on the way: iOS turns a typed `"` into curly quotes, so the parser accepts those. **Follow-up (done in F13):** the database toolbar's icons moved into a Tools menu on phones.
- **F4**: `DatabaseStatus.swift` (levels, summary, refresh schedule), `PostgresHealth.swift` (the quick PostgreSQL rules and queries), `StatusStore.swift`, dots on the home list. The Oracle check is
  the Health screen's, minus the dictionary scans. Checked on a healthy PostgreSQL, one with a failing archiver and a small connection limit, real idle-in-transaction and blocked sessions, Oracle Free 23ai (quick equals
  full, no grants is *limited*, wrong password is *unreachable*) and a dead port. Not testable here: transaction ID age near wraparound (the rule is unit-tested). **For F5:** the PostgreSQL Health screen
  should reuse `PostgresHealth.assess` and add the slower checks (replication slots, cache hit, vacuum).
- **F5**: `PostgresFullHealth.swift` (model, rules, queries), `PostgresHealthView.swift`; the quick rules from F4 are reused unchanged. Added on top: oldest open transaction, orphaned prepared transactions,
  dead rows per table, cache hit, deadlocks, autovacuum off, replication (the existing Replication check), WAL size, a note when the user cannot see everyone's sessions. Checked on a normal server and a deliberately
  broken one (autovacuum off, failing archiver, 30,000 dead rows, an orphaned prepared transaction, an inactive slot) and with a restricted role. **Left for F6:** table and database sizes, bloat estimates, unused indexes.
- **F15**: `DatabaseGroups.swift` (names, ordering, rename/merge, delete, the header summary), `Settings` (groups, order and folded state, with an injectable store so tests never touch real data), grouped home list, the Group field and `GroupsView`. Found by the real-UI test and fixed: a plain button
  ignores empty space, so folding only worked when tapping the text; the whole header row is tappable now. Checked on two real PostgreSQL servers (healthy / failing archiver) and a dead port: group order, membership by position, each
  group's status, folding, rename, delete, and that the databases survive a group delete. Not tested: drag-reordering through the UI (the move logic is unit-tested, including saving and reloading).

---

## F16. SSH terminal tab

Per database: an optional **SSH** setup (host, port, user, password). When it is switched on, the database's tab strip gets an **SSH** tab that opens an interactive terminal on the server,
which stays connected while you switch between the other tabs.

- **Credentials:** SSH host (empty = the database host), port (22), user, password. The password goes in the Keychain (this device only), never in the settings file or the repo.
- **Host keys:** the first connection shows the server's key fingerprint (`SHA256:...`) and asks you to trust it; it is remembered per host and port. If it ever changes the connection is
  **refused**, with a warning, until you forget the old key on purpose. Without this a password login can be intercepted.
- **Face ID** is asked before each session opens (this is a shell on the server).
- **Terminal:** a real terminal emulator (colours, cursor keys, `top`, `vi`), with an Esc / Ctrl / Tab / arrows bar, copy, and resize when the phone rotates or the keyboard opens.
- **Test SSH login** in the database form checks the login and shows the host key.

Out of scope for now: SSH keys (password login only, as requested; a key is safer), jump hosts, port forwarding (tunnelling the database connection through SSH), file transfer.

- **F22**: `QueryRunner.swift` (the statement check, the limits, the exact statements sent, a reader for the row JSON, the PostgreSQL runner), `QuerySnippets.swift`, `QueryView.swift`, `Backend.runQuery`, the "Allow read-only queries" switch in the database form (off by default; Face ID each time the screen opens; nothing kept when it closes). Design above. **PostgreSQL only in v1**; Oracle is not offered.
  Checked: 24 unit tests for layer 1 (every way a write was tried: a second statement, data-modifying `WITH`, `SELECT INTO`, `FOR UPDATE`, `EXPLAIN ANALYZE`, acting functions even qualified, quoted or uppercase, strings / comments / `$$` / `E''` that hide or fake a statement, unclosed things; and harmless look-alikes that must pass); 15 integration tests on a real PostgreSQL 18 for layers 2 and 3: every column type reads back right (json, arrays, bytea, uuid, timestamps, NULL vs empty string, emoji), the cap (`more rows` is known by fetching one extra), a 2-million-row table stops at the cap in milliseconds, the 1 second limit stops `pg_sleep(10)`, **the server refuses a write even when the check is bypassed** (a `nextval`, a `SELECT INTO`, a second statement smuggled through the wrapper), **and a user-defined function that writes passes the check but is stopped by the read-only transaction (nothing changed)**, and no session or transaction is left behind after success, error or timeout. UI: off by default, locked without Face ID, result grid, a refusal in plain words, the server's refusal, the cap notice, snippets, nothing kept after leaving. Found by the tests: PostgreSQL itself also refuses a write hidden in a `WITH` once the statement is wrapped ("must be at the top level"), and two buttons in one list row both fired (fixed).
  **Not done / not tested:** Oracle (see the design); PostgreSQL 14 to 17; a role with only `pg_read_all_data` (the tests ran as a superuser, the check and the read-only transaction do not depend on the role, but the real-world setup the screen recommends was not exercised); statements that run long on the server after the phone gives up (`statement_timeout` stops them on the server, an Oracle-style client-only timeout is not used). The deny list is not complete and says so.
- **F21**: `History.swift` (the rules and the store), `MetricSampling.swift` (the queries), `HistoryView.swift` (Tools > History, three charts and a trend line each), `HistorySection.swift` (Settings > History: switch, size, clear). One sample per database at most once a minute: connections and the limit, sessions waiting, and the cache counters. A sample is taken (one extra short connection) when the home list refreshes, while the History screen is open, and in the F18 background check; there are **gaps while the app was closed, drawn as gaps**. The cache hit ratio is computed from the *change* between two samples (the counters are lifetime totals), and a point is **left out rather than invented** when the counters went backwards (restart or reset), when there was too little traffic, or after a long gap. A trend ("Rising: 7 earlier, 15 now") compares the first and last third of the range and needs a real move (relative and absolute), so noise is "Steady". Stored in one file in the app's folder, numbers and database ids only, **excluded from backups, never sent anywhere**, at most 24 hours and 1,500 samples per database; switching it off or deleting a database forgets it. On by default (it is only numbers); az/tr included.
  Checked: 16 unit tests (keeping, cap, gaps, the hit ratio including resets, trends, the store, a damaged file, backup exclusion, nothing but numbers in the file); on a real PostgreSQL 18 the sample matches what the server was doing (7 sessions, 2 waiting on a lock, limit 40, counters rising after a scan); the UI test watched the charts fill by themselves, saw the connections called "Rising" after eight more sessions opened, switched range, and cleared (screenshot 75). **Not tested:** Oracle live (no Oracle was running; the queries read `v$session`, `v$parameter`, `v$sysstat` and degrade per number if a view is not granted), PostgreSQL 14 to 17, and what a day of real use looks like.
- **F20**: `JobProgress.swift` (model, the one query over the six `pg_stat_progress_*` views, Oracle's `v$session_longops` mapped to the same shape), `JobProgressView.swift` (Tools > Job progress, both kinds), `Backend.jobProgress()`. Read-only. Reloads every 4 seconds only while the screen is open. PostgreSQL: VACUUM / autovacuum, ANALYZE, CLUSTER and VACUUM FULL, CREATE INDEX and REINDEX, base backup, COPY. **Honest bars:** a job with several steps (vacuum, index build, CLUSTER) shows the current step's bar marked "this step", because it restarts with each step; **time left is only shown for jobs that move at a steady pace** (a base backup, a COPY with a known size), never for the others; a COPY with no known total shows a spinner and no percentage. Oracle's own estimate is used as it is. Other users' PostgreSQL jobs need `pg_monitor` (without it the list is simply empty).
  Checked on a real PostgreSQL 18: a throttled VACUUM, a CREATE INDEX, a `pg_basebackup` and a slow COPY TO at the same time: the query returns each with the right table, step, blocks / bytes and percentage (integration tests `testPostgresJobProgress*`), the UI test sees all four and the base backup percentage moves on its own, and the list is empty again when they end (screenshot 74). 7 unit tests for the bar, the wording and the time-left rule. **Not tested:** PostgreSQL 14 to 17 (only 18 was available; the query uses columns that exist since 14), Oracle live this round (its query is the existing Long operations one, checked earlier against Oracle Free 23ai; the mapping is unit tested), CLUSTER and ANALYZE rows in the UI (the query includes them, not exercised).
- **F19**: a WidgetKit extension (`MobileDBAWidget/`, small and medium) and the shared model `Shared/WidgetSnapshot.swift` + `WidgetStyle.swift`. The app writes `widget-status.json` into the App Group `group.az.postgresql.mobiledba` after every status check (home list and the background alert check) and asks WidgetKit to redraw; the widget only reads it. **It never connects to a database and holds no password**; the file has names, groups and levels only (a test checks that host, user, database and error text are not in it). Worst databases are listed first, so a problem is never below the cut ("+N more"). Long press > Edit Widget picks one group or all. "Checked 10 min ago" is always shown: the data is only as fresh as the app's last check (when the app is opened, or when iOS gives it background time for alerts). Settings > Widget has one privacy switch: a home-screen widget is visible without Face ID, so names can be replaced by "Database 1, 2 ...". az/tr included.
  Checked: 12 unit tests (order, group filter, row limit, age wording, file round trip, a broken file reads as empty, nothing sensitive in the file, the App Group folder is really available to the app in the Simulator) and the widget's picture rendered with fixture data in light and dark, small and medium (screenshots 70 to 73). **Not tested:** the widget on a real home screen and iOS refreshing it (WidgetKit decides when; cannot be driven from a test). **Signing:** the widget needs the App Group capability, which a free Personal Team is refused (tried with this project's team): `run_on_device.sh` builds without the widget by default, `--widget` needs a paid team. So on a free team the widget does not exist on the phone.
- **F18**: `Alerts.swift` (the rules, the runner, the background task), `AlertsSection.swift` (Settings > Alerts). Off by default. When on, a `BGAppRefreshTask` (`az.postgresql.mobiledba.alertcheck`, asked for about 15 minutes ahead; iOS decides the real time) runs the same status check as the home list for every database and sends **one** local notification when a database turns critical, again only after it was out of critical. Optional: also when a database cannot be reached, only after **two checks in a row** (a phone without signal is not an outage). The notification text is the database name and the level, nothing else. "Check now" runs the same code in the foreground. What the user already saw on screen updates the memory silently, so it is not alerted later.
  **Keychain trade-off, stated in the app:** a background run needs the database passwords while the phone is locked, so while alerts are on they are stored as "after first unlock" instead of "when unlocked"; switching alerts off puts them back. A password the Keychain will not give (phone not unlocked since boot) means "not checked", never "down".
  Checked: the rules (14 unit tests, incl. the runner and the Keychain class); on a real PostgreSQL 18 filled to its connection limit the UI test got exactly one *Critical* alert, none on the repeat, the unreachable one only on the second miss, and a real iOS banner (screenshots 68, 69). **Not tested:** that iOS actually wakes the app in the background (it decides, and it cannot be forced on a real phone: it needs real days of use); Low Power Mode and Background App Refresh off are only reported in the UI.
- **F17**: `SSHKeys.swift` (reads an unencrypted OpenSSH Ed25519 / ECDSA private key, makes a new Ed25519 key, shows the public line and `SHA256:` fingerprint), `SSHConnection.swift` (offers the key instead of the password; a refused key says "add the public key to authorized_keys"), the "Log in with Password / Private key" picker in the SSH section of the form. The private key is a separate Keychain item (`sshkey.<id>`, this device only), never in UserDefaults, and removed with the database or when the login is switched back to a password. Face ID before each session is unchanged.
  Checked: keys made by `ssh-keygen` (Ed25519, P-256, P-384, P-521) give the same fingerprint as `ssh-keygen -lf`; a key generated in the app is accepted by `ssh-keygen -y` and shows the same public key; against a real OpenSSH server with password login switched off: login and command with the key, an unknown key refused with the clear message, and the UI end to end (generate in the form, authorize, Test SSH login, SSH tab, a file created on the server). **Not supported, and said so in the app:** keys protected by a passphrase (needs bcrypt-pbkdf, not built), RSA keys (swift-nio-ssh has no RSA), and pasting from a file picker (clipboard only). Not tested: Face ID on the phone itself.
- **F16**: `SSHConnection.swift` (swift-nio-ssh engine, host-key trust on first use, one password attempt), `SSHSession.swift` (SwiftTerm terminal that survives tab switches), `SSHTerminalView.swift`, the SSH section of the database form. SwiftTerm is pinned to 1.11.2: 1.12+ needs the Metal toolchain and 1.19+ a build plugin with a trust prompt.
  Checked against OpenSSH in Docker: login, command, interactive shell with window resize, wrong password, rejected key, changed key, dead port (all in `SSHTests`), and the UI up to typing into the terminal (a file was created on the server). Not tested: Face ID on the phone itself (bypassed in the Simulator), RSA-only servers (unsupported by the library).
- **F6**: `PostgresStorage.swift` (queries and the pure rules), `PostgresStorageView.swift`, linked from the PostgreSQL Health screen. Checked on a real PostgreSQL 18 with a 30 MiB table, a table with 43 % dead rows and autovacuum off, an unused, a used and a primary-key index (only the unused one is offered), and in the UI. Bloat is the dead-row share, not a byte estimate (that needs `pgstattuple`).
- **F7**: `OracleStandby.swift` (queries, interval parsing, rules), `OracleStandbyView.swift`, linked from the Oracle Health screen. Checked on Oracle Free 23ai (stand-alone: no ASM, PRIMARY, nothing flagged) and in the UI. **Not live-tested:** ASM disk groups, lag, gaps and shipping errors (no ASM or standby here); those rules are unit-tested only.
- **F8**: `ExecutionPlan.swift` (statement checks, the plan queries, hints), `ExecutionPlanView.swift`, buttons on the statement and session screens. The PostgreSQL plan is taken inside a `DO` block (PostgresNIO cannot send a `$1` statement without values) whose deliberate error carries the plan text, in a read-only transaction that is rolled back. Not tested: PostgreSQL older than 16 with parameters (refused with a message).
- **F9**: `AutoRefresh.swift`, a Refresh menu and the last-updated line on the database screen. The pause switch is the Off choice; it also pauses by itself when the app leaves the foreground. Checked in the UI against a real PostgreSQL: the time stamp advances by itself every 5 s and stops after Off.
- **F10**: `SnapshotText.swift` (pure formatting, unit-tested including the privacy default), Copy and Share rows on the database screen. A `Menu` inside a list row did not open reliably under UI tests, so these are plain rows. The share sheet itself is iOS's; it was not driven in the test.
- **F11**: `AppLock.swift` (state, with an injectable authenticator so it is unit-tested), the cover view, the Settings switch, and the app root that unmounts the content while locked. Found by the UI test: with only a cover on top, the screen behind was still reachable by accessibility, so the content is now removed while locked. Not tested: the real Face ID prompt (the Simulator has none; a DEBUG-only flag stands in).
- **F12**: `Localizable.xcstrings` (270 entries incl. picker labels), `CFBundleLocalizations` in `project.yml`, display sites that showed a `String` now use `LocalizedStringKey`. Checked: the catalogs are in the app, key screens come out translated (unit test), and the real app launched in `az` and `tr` shows translated empty state, settings and form (UI test, screenshots). **Gaps:** strings with interpolated values and error messages built in code are still English; translations are unreviewed machine-written text.
- **F13**: `DatabaseTool` and the Tools menu (compact width) or icon row (regular width) in `TargetDetailView.swift`; `TARGETED_DEVICE_FAMILY` is now iPhone and iPad with all orientations. The 19 UI-test taps on toolbar buttons go through `tapTool`. Checked on iPhone and iPad Pro 11" simulators in portrait and landscape. Not done: a two-column iPad layout, multitasking sizes, a real iPad.
- **F14**: `BulkKill.swift` (rules, criteria, plan, re-check), `BulkActionView.swift`, a Bulk actions item in the Tools menu (hidden unless kill is enabled). Rules: idle in transaction (PostgreSQL), idle, running a query (cancelled on PostgreSQL; Oracle has no cancel, so it ends the session), older than N minutes (1 to 1440), optional user, a cap (default 10, at most 50). Only user sessions are ever listed (PostgreSQL `client backend`, Oracle `type = 'USER'`), so background processes are never touched. Flow: preview the exact sessions and the exact SQL (copyable) > type the session count > confirmation dialog showing the SQL > Face ID > the list is re-read and only sessions that still match are touched; each result is shown. Dry run available. Checked on PostgreSQL 18 (UI test `testBulkActionsEndsOnlyThePreviewedSessions`: 3 idle-in-transaction and 1 idle session held, cap 2 ended exactly the two oldest, the third and the idle one survived). Oracle is covered by unit tests of the SQL and rules only, not a live run. Not done: system accounts are not filtered out (only background processes are), by choice.
- **F26**: `Theme/Theme.swift` (`AppTheme`, `Palette`, `ThemeStore`, `HomeOrder`), `Theme/ThemedViews.swift` (database cards / bars / tiles, home summary, session rows, the Appearance section). Calm (design A) is the default; Classic keeps the original native look as a choice. A theme changes colours, type and the look of the home list and the session lists; the other screens (Health, Top SQL, logs, ...) pick up the theme's light/dark setting, accent colour and monospace type (Console) but keep their layout. Face ID, the SQL preview and the confirmations are not themed. Calm forces light, Console and Signal force dark, Classic follows the phone. Checked on the Simulator against PostgreSQL 18 (UI test `testThemesCanBeChosenInSettings`: all four themes, home, sessions, and a tap into a session). **Not done from the designs:** the bottom tab bar, trend lines and per-database numbers on the cards (the app does not keep history yet, F21), swipe-to-end on Signal (an ending shortcut would skip the preview). Old UI tests that count rows on one screen run in Classic; Calm's cards are taller.
