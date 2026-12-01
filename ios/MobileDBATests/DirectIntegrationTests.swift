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

