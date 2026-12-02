import XCTest
@testable import MobileDBA

/// The direct drivers against REAL servers, from the iOS runtime. Skipped unless the databases are provided:
///   TEST_RUNNER_DIRECT_PG_HOST/PORT/DB/USER/PASSWORD            a PostgreSQL 14+ with pg_stat_statements preloaded and installed
///   TEST_RUNNER_DIRECT_ORA_HOST/PORT/SERVICE/USER/PASSWORD      an Oracle with SELECT on v$session / v$sqlstats / v$sqlarea + ALTER SYSTEM
///   TEST_RUNNER_DIRECT_ORA_LOW_USER/LOW_PASSWORD                an Oracle user that can only log in (no grants)
/// The Simulator shares the Mac's network, so localhost databases work. See scripts/direct_e2e.sh.
final class DirectIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func pgDatabase() throws -> (DirectDatabase, String) {
        guard let host = env["DIRECT_PG_HOST"] else { throw XCTSkip("DIRECT_PG_* not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!
        db.username = env["DIRECT_PG_USER"]!; db.name = "pg"
        return (db, env["DIRECT_PG_PASSWORD"]!)
    }

    private func oraDatabase(low: Bool = false) throws -> (DirectDatabase, String) {
        guard let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("DIRECT_ORA_* not set") }
        var db = DirectDatabase()
        db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.name = "ora"
        db.username = env[low ? "DIRECT_ORA_LOW_USER" : "DIRECT_ORA_USER"]!
        return (db, env[low ? "DIRECT_ORA_LOW_PASSWORD" : "DIRECT_ORA_PASSWORD"]!)
    }

    // MARK: F20 job progress (HOLD_JOBS: the harness runs a throttled VACUUM, a CREATE INDEX, a pg_basebackup and a slow COPY)

    func testPostgresJobProgressShowsTheRealJobsWithTheirSteps() async throws {
        guard env["HOLD_JOBS"] != nil else { throw XCTSkip("HOLD_JOBS not set") }
        let (db, pw) = try pgDatabase()
        var seen: [String: JobProgress] = [:]
        // jobs start a little after each other: look for a while
        for _ in 0 ..< 25 {
            for j in try await PostgresDirect.jobProgress(db, password: pw) where seen[j.kind] == nil || (j.fraction ?? 0) > (seen[j.kind]?.fraction ?? 0) { seen[j.kind] = j }
            if seen["VACUUM"] != nil, seen["CREATE INDEX"] != nil, seen["Base backup"] != nil, seen["COPY TO"] != nil { break }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let vac = try XCTUnwrap(seen["VACUUM"], "no vacuum seen: \(seen.keys)")
        XCTAssertEqual(vac.object, "jobs_t"); XCTAssertEqual(vac.unit, "blocks"); XCTAssertTrue(vac.stepOnly)
        XCTAssertNil(vac.remainingSeconds, "a vacuum has several steps: no time left is claimed")
        XCTAssertGreaterThan(vac.total ?? 0, 100)
        let idx = try XCTUnwrap(seen["CREATE INDEX"], "no create index seen: \(seen.keys)")
        XCTAssertEqual(idx.object, "jobs_i"); XCTAssertNotNil(idx.phase)
        let bk = try XCTUnwrap(seen["Base backup"], "no base backup seen: \(seen.keys)")
        XCTAssertEqual(bk.unit, "bytes"); XCTAssertFalse(bk.stepOnly)
        XCTAssertGreaterThan(bk.total ?? 0, 1_000_000, "the backup size estimate")
        XCTAssertNotNil(bk.fraction)
        let copy = try XCTUnwrap(seen["COPY TO"], "no copy seen: \(seen.keys)")
        XCTAssertNil(copy.fraction, "COPY TO has no known total: no percentage, never a made-up one")
        for j in seen.values { XCTAssertNotNil(j.elapsedSeconds, j.kind); XCTAssertTrue(j.session.hasPrefix("pid ")) }
    }

    func testPostgresJobProgressWhenNothingRunsIsEmpty() async throws {
        guard env["HOLD_JOBS"] != nil else { throw XCTSkip("HOLD_JOBS not set") }
        let (db, pw) = try pgDatabase()
        // wait for the harness' jobs to end (they are bounded), then the list must be empty and not an error
        for _ in 0 ..< 200 where !(try await PostgresDirect.jobProgress(db, password: pw)).isEmpty { try await Task.sleep(nanoseconds: 1_000_000_000) }
        let after = try await PostgresDirect.jobProgress(db, password: pw)
        XCTAssertTrue(after.isEmpty, "\(after.map(\.kind))")
    }

    // MARK: F21 history samples (HIST_CONNS / HIST_WAITING: what the harness holds open: idle sessions, a lock holder with waiters, a scan loop)

    func testPostgresMetricSampleMatchesWhatTheServerIsDoing() async throws {
        guard let conns = Int(env["HIST_CONNS"] ?? ""), let waiting = Int(env["HIST_WAITING"] ?? ""), let max = Int(env["HIST_MAX"] ?? "") else {
            throw XCTSkip("HIST_* not set")
        }
        let (db, pw) = try pgDatabase()
        let s1 = try await PostgresDirect.metricSample(db, password: pw)
        XCTAssertEqual(s1.connections, conns, "client sessions, without the sampling connection itself")
        XCTAssertEqual(s1.maxConnections, max)
        XCTAssertGreaterThanOrEqual(s1.waiting ?? -1, waiting, "sessions blocked on a lock are active and waiting")
        XCTAssertLessThan(s1.waiting ?? 99, conns, "idle sessions are not waiting")
        XCTAssertGreaterThan(s1.cacheHits ?? 0, 0); XCTAssertNotNil(s1.cacheReads)
        // the counters only grow: scanning a table raises the hits
        _ = try await PostgresDirect.withConnection(db, password: pw) { conn in try await PostgresDirect.rows(conn, "SELECT count(*) FROM hist_big") }
        let s2 = try await PostgresDirect.metricSample(db, password: pw)
        XCTAssertGreaterThan((s2.cacheHits ?? 0) + (s2.cacheReads ?? 0), (s1.cacheHits ?? 0) + (s1.cacheReads ?? 0), "the table scan must show in the counters")
        let ratio = History.cacheHit([s1, s2])
        if let p = ratio.first { XCTAssertTrue((0 ... 100).contains(p.value), "\(p.value)") }
    }

    // MARK: Oracle tablespaces (needs a user with SELECT_CATALOG_ROLE; the change tests need ALTER DATABASE / ALTER TABLESPACE
    // and a SMALLFILE scratch tablespace named in DIRECT_ORA_SCRATCH_TS, which they grow and add a file to;
    // DIRECT_ORA_BIGFILE_TS names a bigfile one, which can only be grown)

    func testOracleTablespacesAndDatafilesAreReadCorrectly() async throws {
        let (db, pw) = try oraDatabase()
        let list = try await OracleDirect.tablespaces(db, password: pw)
        for name in ["SYSTEM", "SYSAUX", "USERS", "TEMP"] { XCTAssertNotNil(list.first { $0.name == name }, "\(name) missing: \(list.map(\.name))") }
        XCTAssertEqual(list.first { $0.name == "TEMP" }?.contents, "TEMPORARY")
        for t in list {
            XCTAssertLessThanOrEqual(t.freeBytes, t.allocatedBytes, "\(t.name): free above allocated")
            XCTAssertGreaterThanOrEqual(t.maxBytes, t.allocatedBytes, "\(t.name): max below allocated")
            XCTAssertTrue((0 ... 1).contains(t.usedFractionOfCapacity), t.name)
        }
        let system = try XCTUnwrap(list.first { $0.name == "SYSTEM" })
        XCTAssertGreaterThan(system.usedBytes, 100 * 1_048_576, "SYSTEM is never nearly empty")

        // the files add up to the tablespace, and a tempfile is reported as one
        for name in ["USERS", "TEMP"] {
            let ts = try XCTUnwrap(list.first { $0.name == name })
            let files = try await OracleDirect.datafiles(db, password: pw, tablespace: name)
            XCTAssertFalse(files.isEmpty, name)
            XCTAssertEqual(files.map(\.bytes).reduce(0, +), ts.allocatedBytes, "\(name): file sizes do not add up")
            XCTAssertEqual(files.allSatisfy(\.isTemp), ts.isTemp)
        }
    }

    func testOracleTablespacesNeedTheCatalogRoleAndSayWhat() async throws {
        let (db, pw) = try oraDatabase(low: true)
        do {
            _ = try await OracleDirect.tablespaces(db, password: pw)
            XCTFail("a user with no grants must not read the DBA views")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SELECT_CATALOG_ROLE"), error.localizedDescription)
        }
    }

    func testOracleResizeAndAddDatafileOnTheScratchTablespace() async throws {
        guard let scratch = env["DIRECT_ORA_SCRATCH_TS"] else { throw XCTSkip("DIRECT_ORA_SCRATCH_TS not set") }
        let (db, pw) = try oraDatabase()

        // grow the first file by 10 MiB
        let before = try await OracleDirect.datafiles(db, password: pw, tablespace: scratch)
        let file = try XCTUnwrap(before.first)
        let target = Int(file.bytes / 1_048_576) + 10
        let grow = try StorageScript.resize(file: file, toMiB: target)
        _ = try await OracleDirect.apply(db, password: pw, change: grow)
        let after = try await OracleDirect.datafiles(db, password: pw, tablespace: scratch)
        XCTAssertEqual(after.first { $0.id == file.id }?.bytes, Int64(target) * 1_048_576, "the datafile did not grow")

        // add a file, with autoextend, named from the existing one
        let allSpaces = try await OracleDirect.tablespaces(db, password: pw)
        let ts = try XCTUnwrap(allSpaces.first { $0.name == scratch })
        let path = StorageScript.suggestedPath(for: ts, existing: after)
        XCTAssertFalse(path.isEmpty)
        let add = try StorageScript.addFile(to: ts, path: path, sizeMiB: 10, autoextend: true, nextMiB: 5, maxMiB: 50)
        _ = try await OracleDirect.apply(db, password: pw, change: add)
        let final = try await OracleDirect.datafiles(db, password: pw, tablespace: scratch)
        XCTAssertEqual(final.count, after.count + 1)
        let added = try XCTUnwrap(final.first { $0.name == path })
        XCTAssertEqual(added.bytes, 10 * 1_048_576)
        XCTAssertTrue(added.autoextend)
        XCTAssertEqual(added.maxBytes, 50 * 1_048_576)
        XCTAssertEqual(added.nextBytes, 5 * 1_048_576)

        // the tablespace now totals both files
        let afterSpaces = try await OracleDirect.tablespaces(db, password: pw)
        let refreshed = try XCTUnwrap(afterSpaces.first { $0.name == scratch })
        XCTAssertEqual(refreshed.allocatedBytes, final.map(\.bytes).reduce(0, +))
    }

    func testOracleBigfileTablespaceGrowsButTakesNoSecondFile() async throws {
        guard let big = env["DIRECT_ORA_BIGFILE_TS"] else { throw XCTSkip("DIRECT_ORA_BIGFILE_TS not set") }
        let (db, pw) = try oraDatabase()
        let spaces = try await OracleDirect.tablespaces(db, password: pw)
        let ts = try XCTUnwrap(spaces.first { $0.name == big })
        XCTAssertTrue(ts.bigfile)
        XCTAssertThrowsError(try StorageScript.addFile(to: ts, path: nil, sizeMiB: 10, autoextend: false, nextMiB: 1, maxMiB: nil))
        let files = try await OracleDirect.datafiles(db, password: pw, tablespace: big)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        let target = Int(file.bytes / 1_048_576) + 5
        _ = try await OracleDirect.apply(db, password: pw, change: try StorageScript.resize(file: file, toMiB: target))
        let after = try await OracleDirect.datafiles(db, password: pw, tablespace: big)
        XCTAssertEqual(after.first?.bytes, Int64(target) * 1_048_576)
    }

    func testOracleStorageChangeIsRefusedWhenTheDatabaseDoesNotAllowIt() async throws {
        let (db, pw) = try oraDatabase()
        XCTAssertFalse(db.allowStorageChanges)
        let change = try StorageScript.resize(file: DataFileInfo(id: 1, name: "/x.dbf", isTemp: false, bytes: 1_048_576, maxBytes: 1_048_576, autoextend: false, nextBytes: 0, freeBytes: 0, status: "AVAILABLE"), toMiB: 5)
        do {
            _ = try await DirectBackend(db: db, password: pw).changeStorage(change)
            XCTFail("a database with storage changes off must refuse")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Allow storage changes"), error.localizedDescription)
        }
    }

    // MARK: Oracle health (a user with SELECT_CATALOG_ROLE; the data-dependent ones need the state described in each test)

    func testOracleHealthReadsTheInstanceLimitsAndRecoveryArea() async throws {
        let (db, pw) = try oraDatabase()
        let h = try await OracleDirect.health(db, password: pw)
        XCTAssertEqual(h.status, "OPEN")
        XCTAssertFalse(h.databaseName.isEmpty)
        XCTAssertTrue(h.version.hasPrefix("2") || h.version.hasPrefix("1"), h.version)
        XCTAssertGreaterThan(h.uptimeSeconds, 0)
        let sessions = try XCTUnwrap(h.sessions), processes = try XCTUnwrap(h.processes)
        XCTAssertGreaterThan(sessions.current, 0)
        XCTAssertGreaterThan(try XCTUnwrap(sessions.limit), sessions.current)
        XCTAssertGreaterThan(try XCTUnwrap(processes.limit), 0)
        XCTAssertGreaterThanOrEqual(sessions.peak ?? sessions.current, sessions.current)
        XCTAssertTrue(sessions.counted == (env["DIRECT_ORA_SERVICE"] != "FREE"), "in a PDB the limits are counted by hand, in the root they come from v$resource_limit")
        XCTAssertNotNil(h.invalidObjects)
        if env["DIRECT_ORA_EXPECT_FRA"] != nil {
            let fra = try XCTUnwrap(h.recoveryArea, "the recovery area is configured but was not read")
            XCTAssertGreaterThan(fra.limitBytes, 0)
            XCTAssertGreaterThan(fra.usedBytes, 0)
            XCTAssertEqual(h.logMode, "ARCHIVELOG")
        }
        if env["DIRECT_ORA_EXPECT_ACCOUNT_PROBLEMS"] != nil { XCTAssertGreaterThanOrEqual(h.problemAccounts ?? 0, 3) }
    }

    func testOracleHealthNeedsTheCatalogRoleAndSaysSo() async throws {
        let (db, pw) = try oraDatabase(low: true)
        do {
            _ = try await OracleDirect.health(db, password: pw)
            XCTFail("a user with no grants must not read v$instance")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SELECT_CATALOG_ROLE"), error.localizedDescription)
        }
    }

    func testOracleAlertLogListsRecentErrorsNewestFirst() async throws {
        guard env["DIRECT_ORA_EXPECT_ALERT_ERRORS"] != nil else { throw XCTSkip("DIRECT_ORA_EXPECT_ALERT_ERRORS not set") }
        let (db, pw) = try oraDatabase()
        let log = try await OracleDirect.alertLog(db, password: pw, hours: 24 * 7)
        let entries = log.entries
        XCTAssertEqual(log.isPluggable, env["DIRECT_ORA_SERVICE"] != "FREE", "container: \(log.container)")
        XCTAssertFalse(entries.isEmpty, "the alert log has errors but none were read")
        XCTAssertTrue(entries.allSatisfy { $0.text.contains("ORA-") || $0.text.contains("TNS-") })
        let times = entries.compactMap(\.time)
        let outOfOrder = zip(times, times.dropFirst()).enumerated().filter { $0.element.0 < $0.element.1 }.map { "#\($0.offset): \($0.element.0.timeIntervalSince1970) < \($0.element.1.timeIntervalSince1970)" }
        XCTAssertTrue(outOfOrder.isEmpty, "not newest first: \(outOfOrder.prefix(3))")
        do { _ = try await OracleDirect.alertLog(db, password: pw, hours: 0); XCTFail("hours must be validated") } catch {}
    }

    func testOracleAlertLogNeedsItsOwnGrantAndSaysWhich() async throws {
        let (db, pw) = try oraDatabase(low: true)
        do {
            _ = try await OracleDirect.alertLog(db, password: pw, hours: 24)
            XCTFail("a user with no grants must not read the alert log")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("v_$diag_alert_ext"), error.localizedDescription)   // SELECT_CATALOG_ROLE is not enough for this view
        }
    }

    func testOracleBackupJobsQueryRunsAndTheRowShapeDecodes() async throws {
        let (db, pw) = try oraDatabase()
        _ = try await OracleDirect.backupJobs(db, password: pw)   // the real view (empty when RMAN never ran)
        // the same column types as v$rman_backup_job_details, produced by hand, through the same mapping
        let job = try await OracleDirect.withConnection(db, password: pw) { conn in
            let r = try await OracleDirect.rows(conn, """
            SELECT 7 AS ID, 'COMPLETED WITH WARNINGS' AS STATUS, 'DB FULL' AS INPUT_TYPE, SYSDATE - 1 AS START_TIME,
                   125.5 AS ELAPSED, 1073741824 AS OUT_BYTES FROM dual
            """)
            return try OracleDirect.backupJob(from: try XCTUnwrap(r.first))
        }
        XCTAssertEqual(job.id, 7)
        XCTAssertEqual(job.status, "COMPLETED WITH WARNINGS")
        XCTAssertEqual(job.severity, .warning)
        XCTAssertEqual(job.elapsedSeconds, 125.5, accuracy: 0.001)
        XCTAssertEqual(job.outputBytes, 1_073_741_824)
        let start = try XCTUnwrap(job.start)
        XCTAssertEqual(Date().timeIntervalSince(start), 86400, accuracy: 3600)
    }

    func testOracleLongOperationsShowsARegisteredOperationWithProgress() async throws {
        let (db, pw) = try oraDatabase()
        let block = """
        DECLARE rindex BINARY_INTEGER := DBMS_APPLICATION_INFO.SET_SESSION_LONGOPS_NOHINT; slno BINARY_INTEGER;
        BEGIN
          FOR i IN 1 .. 12 LOOP
            DBMS_APPLICATION_INFO.SET_SESSION_LONGOPS(rindex, slno, op_name => 'Nightly batch load', target_desc => 'ORDERS_STAGE', sofar => i * 5, totalwork => 100, units => 'batches');
            DBMS_SESSION.SLEEP(1);
          END LOOP;
        END;
        """
        let job = Task { try await OracleDirect._run(db, password: pw, sql: [block]) }
        defer { job.cancel() }
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let ops = try await OracleDirect.longOperations(db, password: pw)
        let op = try XCTUnwrap(ops.first { $0.operation == "Nightly batch load" }, "not listed: \(ops.map(\.operation))")
        XCTAssertEqual(op.user?.uppercased(), db.username.uppercased())
        XCTAssertEqual(op.total, 100)
        XCTAssertTrue((0.01 ..< 1.0).contains(op.fraction), "fraction \(op.fraction)")
        XCTAssertTrue(op.id.contains(","))
        try await job.value
        let after = try await OracleDirect.longOperations(db, password: pw)
        XCTAssertNil(after.first { $0.operation == "Nightly batch load" && $0.done >= $0.total }, "a finished operation must not be listed")
    }

    func testOracleAccountIssuesFindLockedExpiredAndExpiringAccounts() async throws {
        guard env["DIRECT_ORA_EXPECT_ACCOUNT_PROBLEMS"] != nil else { throw XCTSkip("DIRECT_ORA_EXPECT_ACCOUNT_PROBLEMS not set") }
        let (db, pw) = try oraDatabase()
        let list = try await OracleDirect.accountIssues(db, password: pw)
        let batch = try XCTUnwrap(list.first { $0.username == "APP_BATCH" })
        XCTAssertTrue(batch.isLocked)
        XCTAssertEqual(batch.unlockScript, "ALTER USER \"APP_BATCH\" ACCOUNT UNLOCK;")
        let report = try XCTUnwrap(list.first { $0.username == "APP_REPORT" })
        XCTAssertTrue(report.isExpired)
        XCTAssertNil(report.unlockScript)
        let web = try XCTUnwrap(list.first { $0.username == "APP_WEB" }, "an open account whose password expires within 7 days")
        XCTAssertEqual(web.status, "OPEN")
        XCTAssertNotNil(web.expiryDate)
        XCTAssertNil(list.first { $0.username == "SYS" }, "Oracle-maintained accounts are left out")
    }

    func testOracleWaitEventsSeeRowLockWaitsAsApplicationClass() async throws {
        guard env["DIRECT_ORA_EXPECT_LOCK_TABLE"] != nil else { throw XCTSkip("DIRECT_ORA_EXPECT_LOCK_TABLE (mdba.t_lock) not set") }
        let (db, pw) = try oraDatabase()
        let holder = Task { try await OracleDirect._run(db, password: pw, sql: ["UPDATE mdba.t_lock SET v = v + 1 WHERE id = 1"], holdSeconds: 12) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let waiter = Task { try await OracleDirect._run(db, password: pw, sql: ["UPDATE mdba.t_lock SET v = v + 1 WHERE id = 1"]) }
        defer { holder.cancel(); waiter.cancel() }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let summary = try await OracleDirect.waitSummary(db, password: pw, samples: 4, intervalMs: 250)
        XCTAssertEqual(summary.samples, 4)
        let app = try XCTUnwrap(summary.groups.first { $0.waitType == "Application" }, "groups: \(summary.groups.map(\.waitType))")
        XCTAssertTrue(app.events.contains { $0.waitEvent.contains("row lock") }, "\(app.events.map(\.waitEvent))")
        XCTAssertTrue(app.hint.contains("row lock"))
        XCTAssertGreaterThanOrEqual(app.avgSessions, 0.5)
    }

    // MARK: database log viewer (PostgreSQL: needs logging_collector = on and DIRECT_PG_LOGGING=1)

    private func logLine(_ marker: String, in db: DirectDatabase, _ pw: String) async {
        _ = try? await PostgresDirect._run(db, password: pw, sql: ["SELECT 1/0 /* \(marker) */"])   // fails on purpose: it is what gets logged
    }

    func testPostgresLogListTailFollowRotationAndSearch() async throws {
        guard env["DIRECT_PG_LOGGING"] != nil else { throw XCTSkip("DIRECT_PG_LOGGING not set") }
        let (db, pw) = try pgDatabase()
        let first = "mdba-log-\(UUID().uuidString.prefix(8))"
        await logLine(first, in: db, pw)
        try await Task.sleep(nanoseconds: 1_500_000_000)

        let files = try await PostgresDirect.logFiles(db, password: pw)
        let current = try XCTUnwrap(files.first)
        XCTAssertGreaterThan(current.size ?? 0, 0)
        XCTAssertEqual(files.map(\.id), files.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }.map(\.id), "newest file first")

        // tail: the failing statement is there, classified, with its STATEMENT line, and the cursor is at the end of the file
        let tail = try await PostgresDirect.logTail(db, password: pw, file: current.id, lines: 100)
        let error = try XCTUnwrap(tail.entries.first { $0.text.contains("division by zero") }, "tail: \(tail.entries.suffix(3).map(\.text))")
        XCTAssertEqual(error.severity, .warning)
        XCTAssertTrue(tail.entries.contains { $0.text.contains(first) })
        XCTAssertLessThanOrEqual(tail.entries.count, 100)
        guard case let .offset(end) = tail.cursor else { return XCTFail("cursor must be a byte offset") }
        XCTAssertGreaterThan(end, 0)

        // follow: only what was appended, each line once
        let second = "mdba-log-\(UUID().uuidString.prefix(8))"
        await logLine(second, in: db, pw)
        var appended: [LogEntry] = [], cursor = end
        for _ in 0 ..< 10 where !appended.contains(where: { $0.text.contains(second) }) {
            try await Task.sleep(nanoseconds: 500_000_000)
            let chunk = try await PostgresDirect.logFollow(db, password: pw, file: current.id, offset: cursor, tailLines: 100)
            appended += chunk.entries
            guard case let .offset(next) = chunk.cursor else { return XCTFail("cursor") }
            XCTAssertGreaterThanOrEqual(next, cursor)
            cursor = next
        }
        XCTAssertTrue(appended.contains { $0.text.contains(second) }, "the new line never arrived")
        XCTAssertFalse(appended.contains { $0.text.contains(first) }, "follow must not repeat what was already read")
        let quiet = try await PostgresDirect.logFollow(db, password: pw, file: current.id, offset: cursor, tailLines: 100)
        XCTAssertTrue(quiet.entries.isEmpty, "nothing new: nothing returned")

        // a cursor beyond the end means the file was truncated or replaced: reset to a fresh tail
        let reset = try await PostgresDirect.logFollow(db, password: pw, file: current.id, offset: cursor + 10_000_000, tailLines: 50)
        XCTAssertTrue(reset.reset)
        XCTAssertTrue(reset.entries.contains { $0.text.contains(second) })

        // search: plain text, newest first, a miss is an honest empty answer
        let hit = try await PostgresDirect.logSearch(db, password: pw, file: current.id, query: "mdba-log-", limit: 50)
        XCTAssertGreaterThanOrEqual(hit.matches.count, 2)
        XCTAssertTrue(hit.matches.allSatisfy { $0.text.lowercased().contains("mdba-log-") })
        XCTAssertTrue(hit.matches.first?.text.contains(second) ?? false, "newest match first")
        XCTAssertTrue(hit.reachedStart)
        let slash = try await PostgresDirect.logSearch(db, password: pw, file: current.id, query: "1/0 /*", limit: 5)
        XCTAssertFalse(slash.matches.isEmpty, "characters like / and * are plain text")
        let miss = try await PostgresDirect.logSearch(db, password: pw, file: current.id, query: "no-such-text-\(UUID().uuidString)", limit: 5)
        XCTAssertTrue(miss.matches.isEmpty)
        XCTAssertTrue(miss.reachedStart)
        let capped = try await PostgresDirect.logSearch(db, password: pw, file: current.id, query: "mdba-log-", limit: 1)
        XCTAssertEqual(capped.matches.count, 1)
        XCTAssertTrue(capped.limitHit)
        do { _ = try await PostgresDirect.logSearch(db, password: pw, file: current.id, query: "  ", limit: 5); XCTFail("empty search") } catch {}

        // rotation: a new file appears, and the old one says so
        _ = try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_rotate_logfile()"])
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await logLine("mdba-log-after-rotation", in: db, pw)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let after = try await PostgresDirect.logFiles(db, password: pw)
        XCTAssertGreaterThan(after.count, files.count, "pg_rotate_logfile should have started a new file")
        let notice = try await PostgresDirect.logFollow(db, password: pw, file: current.id, offset: cursor, tailLines: 100)
        XCTAssertEqual(notice.newerFile, after.first?.id)

        // a name that was never listed cannot be read (no path tricks)
        for bad in ["../postgresql.conf", "/etc/passwd", "nope.log"] {
            do { _ = try await PostgresDirect.logTail(db, password: pw, file: bad, lines: 10); XCTFail("\(bad) must be refused") } catch {}
        }
    }

    func testPostgresLogNeedsPrivilegesAndSaysWhich() async throws {
        guard env["DIRECT_PG_LOGGING"] != nil else { throw XCTSkip("DIRECT_PG_LOGGING not set") }
        let (db, pw) = try pgDatabase()
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let none = "log_none_\(suffix)", mon = "log_mon_\(suffix)"
        _ = try await PostgresDirect._run(db, password: pw, sql: ["CREATE ROLE \(none) LOGIN", "CREATE ROLE \(mon) LOGIN IN ROLE pg_monitor"])
        defer { Task { _ = try? await PostgresDirect._run(db, password: pw, sql: ["DROP ROLE IF EXISTS \(none)", "DROP ROLE IF EXISTS \(mon)"]) } }

        var low = db; low.username = none
        do { _ = try await PostgresDirect.logFiles(low, password: pw); XCTFail("no privilege") } catch {
            XCTAssertTrue(error.localizedDescription.contains("pg_monitor"), error.localizedDescription)
        }
        var monitor = db; monitor.username = mon
        let files = try await PostgresDirect.logFiles(monitor, password: pw)      // pg_monitor may list
        do { _ = try await PostgresDirect.logTail(monitor, password: pw, file: try XCTUnwrap(files.first).id, lines: 10); XCTFail("pg_monitor alone must not read") } catch {
            XCTAssertTrue(error.localizedDescription.contains("pg_read_server_files"), error.localizedDescription)
        }
    }

    // MARK: Oracle alert log viewer (a user that can read v$diag_alert_ext)

    func testOracleAlertLogTailFollowAndSearch() async throws {
        guard env["DIRECT_ORA_EXPECT_ALERT_LOG"] != nil else { throw XCTSkip("DIRECT_ORA_EXPECT_ALERT_LOG not set") }
        let (db, pw) = try oraDatabase()
        let tail = try await OracleDirect.logTail(db, password: pw, lines: 100)
        XCTAssertFalse(tail.entries.isEmpty)
        XCTAssertLessThanOrEqual(tail.entries.count, 100)
        XCTAssertTrue(tail.entries.allSatisfy { $0.time != nil })
        let times = tail.entries.compactMap(\.time)
        XCTAssertEqual(times, times.sorted(), "oldest first, like a file")
        guard case let .record(last) = tail.cursor else { return XCTFail("cursor must be a record id") }
        XCTAssertGreaterThan(last, 0)

        // end a session on purpose: the alert log records it ("KILL SESSION")
        let holder = Task { try await OracleDirect._run(db, password: pw, sql: ["BEGIN DBMS_APPLICATION_INFO.SET_MODULE('mdba-log-test', NULL); END;"], holdSeconds: 20) }
        defer { holder.cancel() }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let live = try await OracleDirect.sessions(db, password: pw)
        let victim = try XCTUnwrap(live.first { $0.user?.uppercased() == db.username.uppercased() }, "the holder session was not listed: \(live.map { $0.user ?? "?" })")
        _ = try await OracleDirect.kill(db, password: pw, sessionID: victim.id)
        var appended: [LogEntry] = [], cursor = last
        for _ in 0 ..< 10 where !appended.contains(where: { $0.text.contains("KILL SESSION") }) {
            try await Task.sleep(nanoseconds: 700_000_000)
            let chunk = try await OracleDirect.logFollow(db, password: pw, after: cursor)
            appended += chunk.entries
            guard case let .record(next) = chunk.cursor else { return XCTFail("cursor") }
            XCTAssertGreaterThanOrEqual(next, cursor)
            cursor = next
        }
        XCTAssertTrue(appended.contains { $0.text.contains("KILL SESSION") }, "the kill never reached the alert log: \(appended.map(\.text))")
        let quiet = try await OracleDirect.logFollow(db, password: pw, after: cursor)
        XCTAssertTrue(quiet.entries.filter { $0.text.contains("KILL SESSION") }.isEmpty, "each record is returned once")

        let hit = try await OracleDirect.logSearch(db, password: pw, query: "kill session", limit: 20)   // case-insensitive
        XCTAssertFalse(hit.matches.isEmpty)
        XCTAssertTrue(hit.matches.allSatisfy { $0.text.uppercased().contains("KILL SESSION") })
        let percent = try await OracleDirect.logSearch(db, password: pw, query: "100%_", limit: 5)          // % and _ are plain characters
        XCTAssertTrue(percent.matches.allSatisfy { $0.text.contains("100%_") })
        let capped = try await OracleDirect.logSearch(db, password: pw, query: "a", limit: 2)
        XCTAssertEqual(capped.matches.count, 2)
        XCTAssertTrue(capped.limitHit)
    }

    func testOracleAlertLogViewerNeedsItsOwnGrant() async throws {
        let (db, pw) = try oraDatabase(low: true)
        do { _ = try await OracleDirect.logTail(db, password: pw, lines: 10); XCTFail("no grant") } catch {
            XCTAssertTrue(error.localizedDescription.contains("v_$diag_alert_ext"), error.localizedDescription)
        }
    }

    // MARK: status dot (home list)

    /// A second PostgreSQL whose WAL archiver is failing and whose connection limit is small (DIRECT_PG2_*).
    private func pg2Database() throws -> (DirectDatabase, String) {
        guard let host = env["DIRECT_PG2_HOST"] else { throw XCTSkip("DIRECT_PG2_* not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG2_PORT"]!)!; db.database = env["DIRECT_PG2_DB"]!
        db.username = env["DIRECT_PG2_USER"]!; db.name = "pg2"
        return (db, env["DIRECT_PG2_PASSWORD"]!)
    }

    func testPostgresStatusIsHealthyOnAQuietServer() async throws {
        let (db, pw) = try pgDatabase()
        let status = await DirectBackend(db: db, password: pw).status()
        XCTAssertEqual(status.kind, .checked, status.summary)
        XCTAssertEqual(status.level, .healthy, status.summary)
        XCTAssertEqual(status.summary, "Healthy")
        XCTAssertNotNil(status.checkedAt)
    }

    func testPostgresStatusSeesAFailingArchiver() async throws {
        let (db, pw) = try pg2Database()
        let quick = try await PostgresHealth.quick(db, password: pw)
        XCTAssertGreaterThan(quick.archiverFailures, 0)
        XCTAssertTrue(quick.archiverFailing)
        let status = await DirectBackend(db: db, password: pw).status()
        XCTAssertEqual(status.level, .critical, status.summary)
        XCTAssertTrue(status.summary.contains("WAL archiving is failing"), status.summary)
    }

    func testPostgresQuickChecksSeeRealIdleTransactionsAndBlockedSessions() async throws {
        let (db, pw) = try pgDatabase()
        let key = Int.random(in: 80_000 ... 89_999)
        // one session sits in a transaction holding a lock; another waits for that lock
        let holder = Task { try await PostgresDirect._run(db, password: pw, sql: ["BEGIN", "SELECT pg_advisory_xact_lock(\(key))"], holdSeconds: 12) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let waiter = Task { try await PostgresDirect._run(db, password: pw, sql: ["BEGIN", "SELECT pg_advisory_xact_lock(\(key))"]) }
        defer { holder.cancel(); waiter.cancel() }
        try await Task.sleep(nanoseconds: 2_500_000_000)

        let q = try await PostgresHealth.quick(db, password: pw)
        XCTAssertGreaterThanOrEqual(q.blockedCount, 1)
        XCTAssertGreaterThan(q.longestBlockedSeconds ?? 0, 1)
        XCTAssertGreaterThan(q.idleInTransactionSeconds ?? 0, 1, "the holder is idle in a transaction")
        XCTAssertGreaterThan(q.connections, 1)
        XCTAssertEqual(q.maxConnections, 100)
        XCTAssertGreaterThan(q.oldestXidAge ?? 0, 0)
        XCTAssertFalse(q.inRecovery)
        var tiny = PostgresHealth.Thresholds()
        tiny.idleInTransactionWarn = 1; tiny.idleInTransactionCritical = 100; tiny.blockedWarn = 1; tiny.blockedCritical = 100
        let issues = PostgresHealth.assess(q, tiny)
        XCTAssertTrue(issues.contains { $0.text.contains("idle in a transaction") }, "\(issues.map(\.text))")
        XCTAssertTrue(issues.contains { $0.text.contains("blocked session") }, "\(issues.map(\.text))")
        XCTAssertEqual(PostgresHealth.assess(q), [], "with the real thresholds, 3 seconds of waiting is not a problem")
    }

    func testPostgresStatusSeesConnectionsNearTheLimit() async throws {
        let (db, pw) = try pg2Database()        // max_connections = 30
        let holders = (0 ..< 25).map { _ in Task { try await PostgresDirect._run(db, password: pw, sql: ["SELECT 1"], holdSeconds: 15) } }
        defer { holders.forEach { $0.cancel() } }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let q = try await PostgresHealth.quick(db, password: pw)
        XCTAssertEqual(q.maxConnections, 30)
        XCTAssertGreaterThanOrEqual(q.connections, 25)
        let issue = try XCTUnwrap(PostgresHealth.assess(q).first { $0.text.hasPrefix("Connections:") }, "no connections issue")
        XCTAssertEqual(issue.severity, .warning, issue.text)       // 26 of 30 is 86 %
    }

    func testAnUnreachableDatabaseIsReportedWithAReason() async {
        var db = DirectDatabase()
        db.kind = .postgres; db.host = "127.0.0.1"; db.port = 1; db.database = "postgres"; db.username = "postgres"; db.name = "dead"
        let status = await DirectBackend(db: db, password: "x").status()
        XCTAssertEqual(status.level, .unreachable)
        XCTAssertTrue(status.summary.hasPrefix("Unreachable: "), status.summary)
        XCTAssertFalse(status.summary.contains("\n"))
        var ora = db; ora.kind = .oracle; ora.database = "FREEPDB1"
        let oraStatus = await DirectBackend(db: ora, password: "x").status()
        XCTAssertEqual(oraStatus.level, .unreachable, oraStatus.summary)
    }

    func testOracleStatusQuickMatchesTheFullHealthCheck() async throws {
        let (db, pw) = try oraDatabase()
        let status = await DirectBackend(db: db, password: pw).status()
        XCTAssertEqual(status.kind, .checked, status.summary)
        let full = try await OracleDirect.health(db, password: pw)
        let quick = try await OracleDirect.health(db, password: pw, full: false)
        XCTAssertNotNil(full.invalidObjects)
        XCTAssertNil(quick.invalidObjects, "the status dot skips the slow dictionary scans")
        XCTAssertNil(quick.problemAccounts)
        XCTAssertEqual(OracleHealth.assess(quick), OracleHealth.assess(full), "the same rules, so the same issues")
        XCTAssertEqual(Set(status.issues), Set(OracleHealth.assess(quick)))
    }

    func testOracleStatusWithoutGrantsIsReachableButLimited() async throws {
        let (db, pw) = try oraDatabase(low: true)
        let status = await DirectBackend(db: db, password: pw).status()
        XCTAssertEqual(status.level, .limited, status.summary)
        XCTAssertTrue(status.summary.contains("SELECT_CATALOG_ROLE"), status.summary)
    }

    func testOracleStatusWithAWrongPasswordIsUnreachable() async throws {
        let (db, pw) = try oraDatabase()
        let status = await DirectBackend(db: db, password: pw + "x").status()
        XCTAssertEqual(status.level, .unreachable, status.summary)
        XCTAssertTrue(status.summary.contains("ORA-01017"), status.summary)
    }

    // MARK: PostgreSQL health overview (DIRECT_PG_* a normal server; DIRECT_PG2_* one with autovacuum off, max_prepared_transactions > 0 and a failing archiver)

    func testPostgresFullHealthReadsEverythingOnANormalServer() async throws {
        let (db, pw) = try pgDatabase()
        let h = try await PostgresHealth.full(db, password: pw)
        XCTAssertTrue(h.version.hasPrefix("PostgreSQL "), h.version)
        XCTAssertGreaterThan(h.uptimeSeconds, 0)
        XCTAssertNotNil(h.startedAt)
        XCTAssertGreaterThanOrEqual(h.connections.total, 1)
        XCTAssertEqual(h.connections.total, h.quick.connections - h.connections.other + h.connections.other, "the breakdown covers the same sessions")
        XCTAssertFalse(h.databases.isEmpty)
        XCTAssertEqual(h.databases.map(\.xidAge), h.databases.map(\.xidAge).sorted(by: >), "oldest first")
        XCTAssertTrue(h.databases.allSatisfy { $0.wraparoundFraction >= 0 && $0.wraparoundFraction <= 1 })
        XCTAssertTrue(h.autovacuumOn)
        XCTAssertNotNil(h.walBytes, "a superuser can list the WAL directory")
        XCTAssertGreaterThan(h.walBytes ?? 0, 0)
        XCTAssertTrue(h.seesAllSessions)
        XCTAssertEqual(h.replication?.role, "primary")
        if let hit = h.cacheHitFraction { XCTAssertTrue((0 ... 1).contains(hit)) }
        XCTAssertEqual(PostgresHealth.assess(h), [], "a quiet new server has nothing to report: \(PostgresHealth.assess(h).map(\.text))")
        var asOracle = db
        asOracle.kind = .oracle
        let wrongEngine = try? await DirectBackend(db: asOracle, password: pw).postgresHealth()
        XCTAssertNil(wrongEngine, "PostgreSQL only")
    }

    func testPostgresFullHealthFindsRealTrouble() async throws {
        let (db, pw) = try pg2Database()
        for leftover in ["ROLLBACK PREPARED 'mdba_orphan'", "DROP TABLE IF EXISTS health_dead"] {      // from an earlier run; one at a time, a failure must not skip the next
            _ = try? await PostgresDirect._run(db, password: pw, sql: [leftover])
        }
        // dead rows (autovacuum is off, so nothing cleans them) and an orphaned prepared transaction
        _ = try await PostgresDirect._run(db, password: pw, sql: [
            "CREATE TABLE health_dead AS SELECT g AS id, md5(g::text) AS v FROM generate_series(1, 60000) g",
            "DELETE FROM health_dead WHERE id % 2 = 0",
        ])
        _ = try await PostgresDirect._run(db, password: pw, sql: ["BEGIN", "SELECT 1", "PREPARE TRANSACTION 'mdba_orphan'"])
        defer {
            Task {
                for cleanup in ["ROLLBACK PREPARED 'mdba_orphan'", "DROP TABLE IF EXISTS health_dead"] { _ = try? await PostgresDirect._run(db, password: pw, sql: [cleanup]) }
            }
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)      // the statistics collector flushes about once a second

        let h = try await PostgresHealth.full(db, password: pw)
        XCTAssertFalse(h.autovacuumOn)
        XCTAssertEqual(h.preparedTransactions, 1)
        XCTAssertGreaterThan(h.oldestPreparedSeconds ?? -1, 0)
        let table = try XCTUnwrap(h.deadTables.first { $0.table == "health_dead" }, "tables: \(h.deadTables.map(\.id))")
        XCTAssertEqual(table.dead, 30_000)
        XCTAssertEqual(table.deadFraction, 0.5, accuracy: 0.05)
        XCTAssertTrue(h.quick.archiverFailing)

        let real = PostgresHealth.assess(h).map(\.text)
        XCTAssertTrue(real.contains { $0.contains("WAL archiving is failing") }, "\(real)")
        XCTAssertTrue(real.contains { $0.contains("Autovacuum is switched off") }, "\(real)")
        XCTAssertTrue(real.contains { $0.hasPrefix("public.health_dead is 50 % dead rows") }, "dead rows: \(real)")
        XCTAssertFalse(real.contains { $0.contains("prepared transaction") }, "a transaction prepared seconds ago is not orphaned yet")

        var tiny = PostgresHealth.FullThresholds()
        tiny.preparedWarn = 1; tiny.preparedCritical = 3600
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let strict = PostgresHealth.assess(try await PostgresHealth.full(db, password: pw), tiny).map(\.text)
        XCTAssertTrue(strict.contains { $0.hasPrefix("1 prepared transaction left open") }, "\(strict)")
    }

    func testPostgresFullHealthSeesAnInactiveReplicationSlot() async throws {
        let (db, pw) = try pg2Database()
        _ = try? await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_drop_replication_slot('mdba_old_slot')"])
        _ = try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_create_physical_replication_slot('mdba_old_slot', true)", "SELECT pg_switch_wal()"])
        defer { Task { _ = try? await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_drop_replication_slot('mdba_old_slot')"]) } }
        let h = try await PostgresHealth.full(db, password: pw)
        XCTAssertEqual(h.replication?.slots.first { $0.slotName == "mdba_old_slot" }?.active, false)
        let issues = PostgresHealth.assess(h)
        XCTAssertTrue(issues.contains { $0.text.hasPrefix("Replication: slot ") && $0.text.hasSuffix("slot is inactive") }, "\(issues.map(\.text))")   // the first inactive slot is named; others may exist
    }

    func testPostgresFullHealthForAUserWhoCannotSeeEverything() async throws {
        let (db, pw) = try pgDatabase()
        let role = "health_low_\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await PostgresDirect._run(db, password: pw, sql: ["CREATE ROLE \(role) LOGIN"])
        defer { Task { _ = try? await PostgresDirect._run(db, password: pw, sql: ["DROP ROLE IF EXISTS \(role)"]) } }
        var low = db; low.username = role
        let h = try await PostgresHealth.full(low, password: pw)                // still works, with what it may read
        XCTAssertFalse(h.seesAllSessions, "this user cannot see other users' sessions")
        XCTAssertNil(h.walBytes, "pg_ls_waldir needs pg_monitor")
        XCTAssertFalse(h.databases.isEmpty)
        XCTAssertFalse(h.version.isEmpty)
    }

    // MARK: kill script shown to the user

    func testKillScriptIsTheExactStatementThatRuns() {
        XCTAssertEqual(KillScript.make(kind: .postgres, mode: .cancel, sessionID: "4242")?.sql, "SELECT pg_cancel_backend(4242);")
        XCTAssertEqual(KillScript.make(kind: .postgres, mode: .terminate, sessionID: "4242")?.sql, "SELECT pg_terminate_backend(4242);")
        // Oracle: both modes end the session, and the script says so
        for mode in KillMode.allCases {
            let s = KillScript.make(kind: .oracle, mode: mode, sessionID: "54,10061")
            XCTAssertEqual(s?.sql, "ALTER SYSTEM KILL SESSION '54,10061' IMMEDIATE;")
            XCTAssertNotNil(s?.note)
        }
        // anything that is not an id of the engine's shape produces no script (and the drivers refuse it as well)
        XCTAssertNil(KillScript.make(kind: .postgres, mode: .cancel, sessionID: "1; DROP TABLE x"))
        XCTAssertNil(KillScript.make(kind: .postgres, mode: .cancel, sessionID: "-5"))
        XCTAssertNil(KillScript.make(kind: .oracle, mode: .terminate, sessionID: "54"))
        XCTAssertNil(KillScript.make(kind: .oracle, mode: .terminate, sessionID: "54,1' OR '1'='1"))
    }

    // MARK: Oracle login roles (SYSDBA)

    /// Databases saved by an older build have no `oracleRole` key: they must still load, as a normal login.
    func testSavedDatabasesWithoutARoleStillLoad() throws {
        let id = UUID().uuidString
        let old = #"{"id":"\#(id)","name":"Old","kind":"oracle","host":"h","port":1521,"database":"X","oracleUsesSID":false,"username":"u","tls":"off","allowKill":false}"#
        let db = try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8))
        XCTAssertEqual(db.oracleRole, .normal)
        var sys = db
        sys.oracleRole = .sysdba
        let back = try JSONDecoder().decode(DirectDatabase.self, from: JSONEncoder().encode(sys))
        XCTAssertEqual(back.oracleRole, .sysdba)
        XCTAssertTrue(sys.summary.hasSuffix("as SYSDBA"), sys.summary)
    }

    func testOracleSysConnectsAsSysdbaButNotAsNormal() async throws {
        guard let sysPassword = env["DIRECT_ORA_SYS_PASSWORD"] else { throw XCTSkip("DIRECT_ORA_SYS_PASSWORD not set") }
        var (db, _) = try oraDatabase()
        db.username = "SYS"
        db.oracleRole = .sysdba
        let report = try await OracleDirect.test(db, password: sysPassword)
        XCTAssertTrue(report.contains("as SYS AS SYSDBA"), report)
        XCTAssertTrue(report.contains("✓ v$session"), report)
        let (other, otherPassword) = try oraDatabase()  // a normal user's session, which the SYSDBA connection must see
        let held = Task { try await OracleDirect._run(other, password: otherPassword, sql: ["SELECT 1 AS N FROM dual"], holdSeconds: 8) }
        defer { held.cancel() }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let sessions = try await OracleDirect.sessions(db, password: sysPassword)
        XCTAssertTrue(sessions.contains { $0.user?.uppercased() == other.username.uppercased() }, "SYSDBA does not see \(other.username)'s session: \(sessions.map(\.user))")

        db.oracleRole = .normal  // SYS may not log in without its privilege: ORA-28009, with a hint that says what to change
        do {
            _ = try await OracleDirect.test(db, password: sysPassword)
            XCTFail("SYS as a normal user must be refused")
        } catch {
            let text = DirectErrors.describe(error)
            XCTAssertTrue(text.contains("28009") && text.contains("Connect as"), text)
        }
    }

    // MARK: PostgreSQL

    func testPostgresConnectionTestAuthenticationAndTLS() async throws {
        let (db, pw) = try pgDatabase()
        let report = try await PostgresDirect.test(db, password: pw)
        XCTAssertTrue(report.contains("Connected to PostgreSQL"), report)
        XCTAssertTrue(report.contains("pg_stat_statements is installed"), report)

        do { _ = try await PostgresDirect.test(db, password: pw + "x"); XCTFail("a wrong password must be refused") } catch {}
        var tlsDb = db
        tlsDb.tls = .on
        do { _ = try await PostgresDirect.test(tlsDb, password: pw); XCTFail("TLS against a server without TLS must fail, not silently downgrade") } catch {}
    }

    func testPostgresSessionsKillAndWaits() async throws {
        let (db, pw) = try pgDatabase()
        // an idle-in-transaction session, and a sleeping one
        let idle = Task { try await PostgresDirect._run(db, password: pw, sql: ["BEGIN", "SELECT txid_current()"], holdSeconds: 30) }
        let sleeper = Task { try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_sleep(6)"]) }
        defer { idle.cancel(); sleeper.cancel() }
        try await Task.sleep(nanoseconds: 1_500_000_000)

        let sessions = try await PostgresDirect.sessions(db, password: pw)
        let victim = try XCTUnwrap(sessions.first { $0.state == "idle in transaction" }, "idle-in-transaction session not listed: \(sessions.map(\.state))")
        XCTAssertNotNil(sessions.first { $0.state == "active" && ($0.query ?? "").contains("pg_sleep") })

        let waits = try await PostgresDirect.waitSummary(db, password: pw, samples: 3, intervalMs: 200)
        XCTAssertEqual(waits.samples, 3)
        XCTAssertNotNil(waits.groups.first { $0.waitType == "Timeout" }?.events.first { $0.waitEvent == "PgSleep" }, "\(waits.groups.map(\.waitType))")

        let repl = try await PostgresDirect.replication(db, password: pw)
        XCTAssertEqual(repl.role, "primary")

        let message = try await PostgresDirect.kill(db, password: pw, sessionID: victim.id, mode: .terminate)
        XCTAssertTrue(message.contains("pg_terminate_backend") && message.hasSuffix("true"), message)
        try await Task.sleep(nanoseconds: 800_000_000)
        let after = try await PostgresDirect.sessions(db, password: pw)
        XCTAssertNil(after.first { $0.id == victim.id }, "the killed session is still there")
    }

    func testPostgresLockTreeFromARealPileUp() async throws {
        let (db, pw) = try pgDatabase()
        let key = Int.random(in: 70_000 ... 79_999)
        // holder takes an advisory lock and keeps it; two waiters queue behind it
        let holder = Task { try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_advisory_lock(\(key))"], holdSeconds: 12) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let w1 = Task { try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_advisory_lock(\(key))"]) }
        let w2 = Task { try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_advisory_lock(\(key))"]) }
        defer { holder.cancel(); w1.cancel(); w2.cancel() }
        try await Task.sleep(nanoseconds: 2_000_000_000)

        let sessions = try await PostgresDirect.sessions(db, password: pw)
        let blocked = sessions.filter { !$0.blockedBy.isEmpty }
        XCTAssertGreaterThanOrEqual(blocked.count, 2, "blockedBy not read: \(sessions.map { "\($0.id) \($0.state ?? "-") \($0.blockedBy)" })")
        let tree = Analysis.buildLockTree(sessions)
        XCTAssertEqual(tree.first?.descendants, 2, "tree: \(tree.map { "\($0.session.id)+\($0.descendants)" })")
    }

    func testPostgresTopSqlOrderingsAndSafety() async throws {
        let (db, pw) = try pgDatabase()
        for _ in 0 ..< 3 {
            try await PostgresDirect._run(db, password: pw, sql: ["SELECT pg_sleep(0.3) /* xctest-topsql */"])
        }
        let top = try await PostgresDirect.topSql(db, password: pw, order: .totalTime, limit: 50)
        XCTAssertTrue(top.available, top.reason ?? "")
        XCTAssertEqual(top.source, "pg_stat_statements")
        let sleep = try XCTUnwrap(top.statements.first { $0.query.contains("xctest-topsql") }, "the test statement is missing")
        XCTAssertGreaterThanOrEqual(sleep.calls, 3)
        XCTAssertGreaterThan(sleep.meanMs, 250)
        for order in SqlOrder.supported(for: .postgres) {
            let r = try await PostgresDirect.topSql(db, password: pw, order: order, limit: 5)
            XCTAssertTrue(r.available, "\(order)")
        }
        do { _ = try await PostgresDirect.topSql(db, password: pw, order: .cpu, limit: 5); XCTFail("cpu is Oracle-only") }
        catch let e as BackendError { XCTAssertTrue((e.errorDescription ?? "").contains("not available for PostgreSQL")) }
        XCTAssertFalse(top.statements.contains { $0.query.contains("pg_stat_activity") }, "monitoring queries must be hidden by default")
    }

    // MARK: Oracle

    func testOracleConnectionTestAuthenticationAndPrivileges() async throws {
        let (db, pw) = try oraDatabase()
        let report = try await OracleDirect.test(db, password: pw)
        XCTAssertTrue(report.contains("Connected to Oracle"), report)
        XCTAssertTrue(report.contains("✓ v$session") && report.contains("✓ v$sqlstats"), report)
        do { _ = try await OracleDirect.test(db, password: pw + "x"); XCTFail("a wrong password must be refused") } catch {}

        let (low, lowPw) = try oraDatabase(low: true)
        let lowReport = try await OracleDirect.test(low, password: lowPw)  // connects fine, but says what it cannot do
        XCTAssertTrue(lowReport.contains("Cannot read v$session"), lowReport)
        let top = try await OracleDirect.topSql(low, password: lowPw, order: .totalTime, limit: 5)  // a REAL ORA-00942 becomes a setup message
        XCTAssertFalse(top.available)
        XCTAssertTrue((top.reason ?? "").contains("GRANT SELECT ON sys.v_$sqlstats"), top.reason ?? "")
    }

    func testOracleSessionsTopSqlAndKill() async throws {
        let (db, pw) = try oraDatabase()
        let (low, lowPw) = try oraDatabase(low: true)
        // a second session to look at, then kill
        let holder = Task { try await OracleDirect._run(low, password: lowPw, sql: ["SELECT /* xctest-ora-top */ COUNT(*) FROM dual"], holdSeconds: 30) }
        defer { holder.cancel() }
        try await Task.sleep(nanoseconds: 1_500_000_000)

        let sessions = try await OracleDirect.sessions(db, password: pw)
        let victim = try XCTUnwrap(sessions.first { ($0.user ?? "").uppercased() == low.username.uppercased() }, "second session not listed: \(sessions.map(\.user))")
        XCTAssertTrue(victim.id.contains(","), "Oracle ids are sid,serial#")

        let top = try await OracleDirect.topSql(db, password: pw, order: .totalTime, limit: 20)
        XCTAssertTrue(top.available, top.reason ?? "")
        XCTAssertEqual(top.source, "v$sqlstats")
        XCTAssertFalse(top.statements.isEmpty)
        for order in SqlOrder.supported(for: .oracle) { _ = try await OracleDirect.topSql(db, password: pw, order: order, limit: 5) }
        do { _ = try await OracleDirect.topSql(db, password: pw, order: .wal, limit: 5); XCTFail("wal is PostgreSQL-only") }
        catch let e as BackendError { XCTAssertTrue((e.errorDescription ?? "").contains("not available for Oracle")) }

        let message = try await OracleDirect.kill(db, password: pw, sessionID: victim.id)
        XCTAssertTrue(message.hasPrefix("ALTER SYSTEM KILL SESSION"), message)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let after = try await OracleDirect.sessions(db, password: pw)
        XCTAssertNil(after.first { $0.id == victim.id && $0.state != "killed" }, "the killed session is still active")
    }
}

