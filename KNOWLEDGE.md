# KNOWLEDGE.md: project knowledge for future development

Lessons, rules and recipes taken from the project's history (145 commits, F1 to F83). Read this before starting a feature.
**Keep it alive:** when a change had to be made the same way twice, or a bug taught something, add it to
[Recurring changes](#3-recurring-changes-checklists) or [Lessons](#5-lessons-learned-bugs-that-cost-time) in the same commit as the fix.

Related files: [README.md](README.md) (user-facing docs, screenshots, test how-to), [FEATURES.md](FEATURES.md) (the F-numbered backlog and
the detailed notes per feature), [DESIGN_VARIANTS.md](DESIGN_VARIANTS.md) (theme mock-ups).

---

## 1. What this project is

An iPhone app (SwiftUI, iOS 17+) for on-call DBA work on **PostgreSQL** and **Oracle**. The phone connects to the databases **directly**
(pure-Swift drivers PostgresNIO and OracleNIO, no libpq/OCI, no server in between). History: it started with a Python FastAPI gateway
(push, audit, Secure Enclave kill proof); that was **removed** (`chore!: remove the gateway server`) because direct mode made it
unnecessary and a free Apple ID cannot sign a push entitlement. Do not reintroduce a server without an explicit decision.

```mermaid
flowchart LR
    A[iPhone app<br/>SwiftUI] -- PostgresNIO --> P[(PostgreSQL)]
    A -- OracleNIO --> O[(Oracle)]
    A -- swift-nio-ssh --> S[Database host: terminal, pgBackRest, resources]
```

### Layout

| Path | What lives there |
|---|---|
| `ios/MobileDBA/Direct/` | Models, pure rules, SQL text and queries per feature (`PostgresRisks.swift`, `Maintenance.swift`, `OracleUserAdmin.swift` ...). `Backend.swift` / `DirectDatabase.swift` / `PostgresDirect.swift` / `OracleDirect.swift` are the entry points. |
| `ios/MobileDBA/Views/` | SwiftUI screens, one file per tool. `ToolCatalog.swift` is the Tools sheet; `TargetDetailView.swift` the database screen. |
| `ios/MobileDBA/Services/` | Settings, Keychain, Alerts, AppLock, StatusStore, WidgetPublisher. |
| `ios/MobileDBA/Localizable.xcstrings` | English, Azerbaijani (az), Turkish (tr). |
| `ios/MobileDBATests/` | Unit tests and `*IntegrationTests` (real servers, skipped when the env is not set). |
| `ios/MobileDBAUITests/` | `DirectAccessTests` (real-server UI), `ScreenshotTests`, `UITestSupport`. |
| `ios/project.yml` | XcodeGen spec. The `.xcodeproj` is **generated and git-ignored**. |
| `backend/` | Python **reference logic and lab tooling only** (pile-up scripts, demo lab, fixture generator). Not shipped. |
| `scripts/` | `generate_project.sh`, `run_on_device.sh`, `direct_e2e.sh`, `take_screenshots.sh`, `make_icon.swift`. |

### Pattern used by every tool

1. `Direct/<Feature>.swift`: plain value types, **pure rule functions** (testable without a database), the SQL as constants, thresholds.
2. A method on `Backend` that runs the queries (the same call for PostgreSQL and Oracle where possible).
3. `Views/<Feature>View.swift`: only presentation.
4. Findings that matter also feed the **status dot**, the **alerts** and the **widget** through `PostgresHealth` / `AlertRules`.

---

## 2. Rules that must not be broken

### Safety model (product)
- **Read-only by default.** Every write feature has a per-database switch that is **off by default**: kill, storage changes, maintenance and
  Risk fixes, users and permissions (`allowAdmin`), read-only queries. An **imported** database must never arrive with a switch on
  (test it: "the import reset").
- **Show the exact SQL first**, with Copy; the confirmation shows it again; nothing runs until confirmed. **Dry run** changes nothing.
- **Face ID before every change**, fail closed (no passcode or biometrics means no change). Typed name or typed words for anything destructive.
- **Executors accept only the statement shapes the feature builds.** Validate and quote names (quote and backslash injection tests are required).
- **Read back after a change** and report what the server did, not what we sent.
- **Never offer** what is hard to undo: dropping tables or databases, superusers, special attributes. Drop-user only when the user owns and holds nothing.
- Fixes suggested for the user (bloat, FK index, widening a sequence, ANALYZE) are **shown to copy and never run** unless a write feature explicitly covers them.
- **Privacy:** nothing sensitive in the change log, widget file, notifications or Siri answers (names and levels only). Passwords live in the Keychain only.
  Query text must not land in the change log; passwords are logged as `'********'`.
- A check the user may not run is **"not checked"**, never "fine". A privilege gap is named (which grant is missing).
- Credentials never in code or arguments: environment variables (`DIRECT_PG_*`, `DIRECT_ORA_*`, `TEST_RUNNER_*`), `~/.pgpass`.

### Engineering
- Support **PostgreSQL 14+** minimum; verify new PostgreSQL work on **15 and 17** (18 was the first target; "verified on PostgreSQL 15 and 17" is the
  standard in commit messages). PG16+ features (`pg_stat_io`) must degrade with a message on older versions.
- Oracle is verified on **Oracle Free 23ai** in Docker; 12c/19c and RAC are untested (say so).
- Do not guess when data is missing: say "cannot be settled" and stop (e.g. `HBA` matching).
- Prefer `pg_stat_*` views and system catalogs; no extension required unless the screen says so (`pg_stat_statements` is explained, not assumed).
- Never run an expensive scan for the status dot. The dot's cost is guarded by `StatusCostTests`; a new finding must come from one cheap query.
- Background work (alerts, widget) never connects from the widget; the widget only reads `widget-status.json` from the App Group.
- Pins: `OracleNIO` exactly `1.0.0-rc.4`, `swift-nio-ssh` exactly `0.15.3`, `SwiftTerm` exactly `1.11.2`
  (1.12+ needs the Metal toolchain, 1.19+ a build plugin with a trust prompt). Do not bump without a reason and a full test run.
- Conventional commits (`feat:`, `fix:`, `test:`, `docs:`, `chore:`); the message says **what was verified and where**.
- Code comments and docs in English. Mermaid for diagrams. Shell scripts: `set -euo pipefail`, a `--dry-run`, and rollback/cleanup (the pile-up scripts clean up by themselves).

---

## 3. Recurring changes (checklists)

These are the changes that repeat for almost every feature. Use them as a checklist; the git history shows each was needed again and again.

### A. Every new feature (F-number)
- [ ] Add a row to the **table in `FEATURES.md`** (`| F84 | idea | engines | status | from |`) and a **notes section** (files, what is checked, **Not tested:**).
- [ ] Add a line to **README.md**: "Tools added later" list (or its own section) and, if it has a screen, screenshots.
- [ ] Put the tool in **`ToolCatalog.swift`** (purpose group, search keywords); `ToolCatalogTests` must pass.
- [ ] Unit tests for every rule **and every look-alike that must not be flagged**; `*IntegrationTests` against a real server.
- [ ] Update the UI test (`DirectAccessTests`) if the screen is reachable; screenshots via `scripts/take_screenshots.sh`.
- [ ] Strings: see C.
- [ ] A new method on the `Backend` protocol must be added to **both** `DirectBackend` (`Direct/Backend.swift`) and `MissingBackend` (`Services/Settings.swift`), or the app does not compile.
- [ ] An Oracle-only or PostgreSQL-only tool also needs its case in `DatabaseTool.available(for:)` (`Views/TargetDetailView.swift`), plus title, symbol, identifier and destination there, and a group in `ToolCatalog.swift`.
- [ ] Mark status `done` only after it ran against a real server; otherwise `partial` and write what was not tested.

### B. A new Risk / status-dot / alert finding (PostgreSQL), the most frequent change (F63 to F82)
Files touched in the last commits of this kind: `Direct/PostgresRisks.swift`, `Direct/PostgresHealth.swift` (threshold and dot),
`Views/RisksView.swift`, `Localizable.xcstrings` (about 16 entries), `RiskTests.swift`, `RiskIntegrationTests.swift`, `FEATURES.md`, `README.md`.
- [ ] One **cheap** query; judged by a pure function with named thresholds.
- [ ] Add the threshold to **`AlertLimits.swift`** only if the user should be able to tune it; the defaults must equal the previous behaviour (a unit test compares).
- [ ] The finding appears in **three places**: the Risks screen, the status dot, the alert. Check all three (the UI test `RISKUI_EXTRA` covers rows and findings).
- [ ] Wording says what to look at and gives the statement to copy where one exists.
- [ ] Verified on PostgreSQL 15 and 17 with a deliberately created fault (damaged page, orphaned prepared transaction, unlogged table ...). Put the way to create the fault in the integration test.
- [ ] Update the "database report" (`HealthReport`) if the check is a read-only one, so the Markdown report stays complete.

### C. Any user-visible string
- [ ] Add **en, az and tr** to `Localizable.xcstrings`. A missing az/tr entry has been fixed after the fact more than once (Bulk actions, Import messages).
- [ ] **Edit `Localizable.xcstrings` as text, never by loading and re-dumping it as JSON**: the file has duplicate keys and a rewrite silently drops them (and reformats ~100 lines).
- [ ] Display sites must take `LocalizedStringKey`, not `String`, or the translation is silently skipped.
- [ ] Messages **built in code** (errors, counts, durations) are still English-only (F25 `partial`); do not add more without a plan.
- [ ] `LocalizationTests` must pass.

### D. A change to the Python reference logic (`base.py`, `waits.py`, `replication.py`, Oracle row mapping)
- [ ] Re-run `backend/scripts/make_swift_fixtures.py` and **commit `ios/MobileDBATests/Fixtures/analysis_cases.json` with the change**; `AnalysisEquivalenceTests` requires identical output (1e-9 on numbers).

### E. A new setting stored per database
- [ ] Add it to `Services/Settings.swift` and the database form; **old saved databases must still load** (default value, a compatibility test).
- [ ] Decide what happens on **export/import** (`Transfer.swift`): write switches reset to off, secrets only when the passphrase option is chosen.
- [ ] Mind the Keychain class: while alerts are on, passwords are "after first unlock"; a password the Keychain will not give means "not checked", never "down".

### F. A new dependency or capability
- [ ] Edit **`ios/project.yml`**, then `scripts/generate_project.sh`. Never commit the generated project or the generated `Info.plist` / entitlements.
- [ ] Re-check signing with a **free Apple ID**: no push, no App Group by default (the widget is optional, `project.nowidget.yml`, `--widget`).
- [ ] Widget extension must carry the same `CURRENT_PROJECT_VERSION` as the app.

### G. After a change to anything the UI tests drive
- [ ] Run the UI test; fix the test **and** note the quirk in section 5 if it was a SwiftUI/XCTest behaviour.

---

## 4. How to build, run and test

```bash
brew install xcodegen
scripts/generate_project.sh && open ios/MobileDBA.xcodeproj          # needs full Xcode 15+

# The Simulator name 'iPhone 17 Pro' may not exist on this machine; use -destination 'id=<UDID>' from `xcrun simctl list devices`.
# Set DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer first (xcode-select may point to the command line tools).
# Unit tests (no database needed; integration tests skip themselves)
xcodebuild test -project ios/MobileDBA.xcodeproj -scheme MobileDBA \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:MobileDBATests

# Python reference tests
cd backend && python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt && .venv/bin/python -m pytest

# Real servers: the same xcodebuild with TEST_RUNNER_DIRECT_PG_* and/or TEST_RUNNER_DIRECT_ORA_* in the environment
# Whole app in the Simulator against real databases (--dry-run prints the plan)
DIRECT_PG_HOST=... DIRECT_PG_PORT=... DIRECT_PG_DB=... DIRECT_PG_USER=... DIRECT_PG_PASSWORD=... scripts/direct_e2e.sh --dry-run

scripts/run_on_device.sh --team ABCDE12345 --dry-run                 # real iPhone; free Apple ID profile expires in 7 days
backend/.venv/bin/python backend/scripts/demo_lab.py --dry-run       # throwaway PG primary + standby with realistic trouble
scripts/take_screenshots.sh                                          # regenerates docs/screenshots/*.png
```

Test infrastructure worth reusing:
- **Disposable Oracle:** `docker run ... gvenzl/oracle-free:slim-faststart` (service `FREEPDB1`). Grants on `V_$` views must be made as **SYS**, SYSTEM is not enough.
  `SYS` needs *Connect as SYSDBA* in the form, otherwise ORA-28009. `v$session` is per instance: on RAC use one instance, not the SCAN listener.
- **Disposable PostgreSQL:** local binaries via the demo lab (`--pg-bin DIR`). For wraparound / autovacuum tests use `autovacuum_naptime = 1s`.
- **Disposable SSH:** OpenSSH in Docker (login, key login, changed key, dead port, resize). RSA-only servers are unsupported by the library.
- **Lock pile-ups** use advisory locks (PG) and `DBMS_LOCK` (Oracle): no tables, tagged `mobile-dba-pileup-<id>`, with lock and idle timeouts so they clean up by themselves.
  Start each pile-up **right before its own test** (sessions carry a 120 s `lock_timeout`).
- Tests must be **independent of a shared server**: create what they need, tag it, remove it, use random names.
- The Simulator **bypasses Face ID** (a DEBUG-only flag stands in); it cannot prove iOS background wake-ups, the real widget, AirDrop or the share sheet.
  Always list these under **Not tested**.

---

## 5. Lessons learned (bugs that cost time)

### PostgreSQL behaviour
- **A WAL-streaming client is not a lagging standby.** `pg_receivewal`/Barman never report a replay position and flush only per full segment, so "lag"
  grows by the hour on a quiet server. Judge a client with no replay position by **write lag in time only**. (Found by an old UI test meeting a new server.)
- **`VACUUM` by a non-owner silently does nothing** (a warning, no error). Refuse such tables up front, or "Done" is a lie.
- **Size functions lock every table.** One table under an exclusive lock froze the whole Storage list for the 20 s timeout. Give up on exact sizes after
  1.5 s and fall back to catalog page counts, marked as estimates. Same weakness applies to any list that calls `pg_total_relation_size`.
- **`pg_stat_statements` setups vary:** installed in a schema not on `search_path` (qualify from `pg_extension`), or left at an old version after an upgrade
  (`column "total_exec_time" does not exist`). Give a clear message and the fix, never a bare "does not exist".
- **PostgresNIO cannot send a `$1` statement without values.** Execution plans are taken in a `DO` block whose deliberate error carries the plan text,
  inside a read-only transaction that is rolled back. Parameterized plans are refused on PostgreSQL older than 16.
- Rules for ranges: a `MAXVALUE` partition, descending sequences, inherited role membership and empty-schema grants each needed a fix after review;
  test the **edge** of every range rule, not only the middle.
- Statements that run on the server after the phone gives up are only stopped by `statement_timeout`; set it on every read-only runner.

### Oracle behaviour
- No per-statement cancel through SQL: cancel and terminate both run `ALTER SYSTEM KILL SESSION 'sid,serial' IMMEDIATE`, and the script says so.
- Pluggable databases: limits are counted from `v$session`/`v$process`, the alert log is scoped to the PDB with a note.
- Dictionary scans are slow: the status dot uses the Health rules **without** them.
- ASM, Data Guard lag and gaps are **unit-tested only** (no live environment); say so.

- **`v$sysmetric` is empty inside a pluggable database** (it holds the container's metrics), so anything built on it shows nothing on `FREEPDB1`. `v$sysstat`, `v$osstat`, `v$sys_time_model` and `v$system_event` work there: take counters and difference them. `CPU used by this session` is only updated when a call ends, so a long statement shows almost no CPU; use `DB CPU` from `v$sys_time_model`.
- PostgreSQL's stats are cumulative: rates need two readings and a counter can go down (restart, `pg_stat_reset`): give no rate for that step, never a negative one.

### SwiftUI, XCTest and concurrency
- **A `Menu` inside a list row did not open reliably under UI tests**; use plain rows (share/copy rows).
- With only a cover view over the content, the screen behind stays reachable by accessibility: **unmount the content while locked** (app lock).
- **Main-actor-only call from a background task crashed the app** when a screen opened: create backends (they read the Keychain) on the main actor
  *before* the parallel read.
- Lazy lists: UI tests must **scroll to the element** and for the last row of a group scroll *down*, not up (Reset button). Text fields need **keyboard focus** before typing.
  These cost four consecutive `test:` commits; build scroll-to helpers in `UITestSupport` instead of per-test hacks.
- **The add-database form is a lazy list**: on a smaller Simulator (iPhone 17, not 17 Pro) the User and Password rows do not exist until scrolled to, so `fillForm` scrolls to them first. A tool opened before is listed twice in the Tools sheet (Recent and its group), so `tapTool` takes the first match. Fix helpers, not single tests.
- A screenshot shows what the database reports: set `oracledb.defaults.program` (or the equivalent) in lab scripts, or the local file path and host name end up in a committed image.
- A live screen needs a **workload that is still running** when the test looks: start it right before the test, make it run for minutes, and do not overload the Mac (two Oracle burners plus pgbench made every UI step slow and the readings time out). Check the screenshot shows load, not an idle server. In lazy lists check rows **in on-screen order** (rows scrolled off the top disappear) and scroll in half-screen steps (`scrollDown(to:)`).
- A write-ordering race in file stores (history, change log) caused out-of-order writes: serialize writes; the change-log test hammers it with 200 threads.
- Wait-event chart labels overlapped bars and byte sizes read "Zero KB": use explicit formatters (`0 B`, MiB) and look at screenshots, not only logic.
- **Flaky test:** a 3-letter word can appear in random base64 by chance. Never assert "string X is absent" with a short needle; use a long marker.

### Build, signing, device
- A **free Apple team cannot register the App Group**, so the widget is **off by default** in device builds (`--widget` to add it). Push was removed for the same reason.
- `.xcodeproj`, `Info.plist` and entitlements are generated; a stale generated file after editing `project.yml` is the first suspect for odd build errors.
- A free profile lasts 7 days and 3 apps; saved databases survive reinstall (Keychain).

### Process
- **Verify, then claim.** The most valuable commits say "verified on PostgreSQL 15 and 17" or "against a real OpenSSH server". Features reported
  working from unit tests alone later needed fixes (WAL client, `pg_stat_statements`, VACUUM owner).
- A code review of a batch of features found 9 bugs at once (commit `04e84c6`): review after every few features, especially for range maths and fail-closed checks.
- Commits that say "the rerun is still in progress" or "not yet run to completion" mean the test suite was left unproven. Finish the run before the next feature.
- Documentation drifts: README and FEATURES were updated in the same commit as the feature in the good cases and in a separate `docs:` catch-up commit in the bad ones.

---

## 6. Design conventions

- Themes: **Calm** (default), Console, Signal, Classic. A theme changes colours, type and the home/session lists; other screens stay neutral.
  Dark and light both must be checked (`APPEARANCE=light` for screenshots).
- Status: healthy, warning, critical, unreachable (with a plain reason), reachable-but-limited (names the missing grant). Worst finding first.
- Every list that can be empty says why ("a healthy server says so"); every check names what it could not read.
- iPhone and iPad, all orientations; toolbar actions go through the **Tools** sheet (`tapTool` in UI tests).
- Languages en/az/tr; native review of az/tr is still open (F25).
- History on the phone (size series 60 days, XID series, samples at most once a minute) is **excluded from backups** and forgotten with its database.

---

## 7. Known gaps and open items

- Oracle: wait classes, Data Guard lag live test, RAC (`gv$`), 12c/19c, real per-statement cancel (`ALTER SYSTEM CANCEL SQL`, 19c+). Oracle in export/import not exercised.
- PostgreSQL 14 to 17 coverage for features first built on 18 (users and permissions: the 16+ role-creator rule seen only on 18).
- Real-device only: Face ID, background alert wake-up, widget refresh, share sheet, AirDrop, Files hand-over.
- F25 native review of az/tr and translation of messages built in code.
- Risks UI test rerun for F72 to F80 (`RISKUI_EXTRA`) was left in progress at the last commits.
- No second approver for kills (needs a server; out of scope in direct mode).

---

## 8. Change log of this file

| Date | Change |
|---|---|
| 2026-12-10 | Added the pluggable-database metrics, live-workload and scroll lessons (learned adding F85). |
| 2026-12-10 | F86 (waits by session) added; its real test needs a holder and a waiter on one row (`HOLD_WAITS`, `HOLD_WAITSUI`). |
| 2026-12-10 | F87 (top SQL by CPU) added; a real Oracle test must run its statements as an ordinary user because built-in schemas (SYSTEM) are filtered out of the statement lists. |
| 2026-12-10 | F88 (top SQL by I/O) added; lesson: Oracle v$sqlstats counts a statement run in a PL/SQL block on the block as well, so rankings and shares must leave blocks out. |
| 2026-12-10 | Added the lazy-form / duplicate-tool / screenshot-privacy lessons (learned running the F84 UI test). |
| 2026-12-10 | Added the Backend/MissingBackend, tool-registration, xcstrings and Simulator-id notes (learned adding F84). |
| 2026-12-10 | First version, written from the repository history up to commit `82c4a76` (F83). |
