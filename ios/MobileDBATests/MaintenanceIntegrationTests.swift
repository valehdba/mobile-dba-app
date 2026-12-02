import XCTest
import PostgresNIO
@testable import MobileDBA

/// F36 against a real PostgreSQL (TEST_RUNNER_HOLD_MAINT=1, MAINT_PORT; trust authentication): the four statements really run and are read back, a user who
/// does not own the table is refused (and the test shows why: PostgreSQL itself would silently do nothing), a locked table fails fast, and everything is logged.
final class MaintenanceIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database(user: String = "postgres", allow: Bool = true) throws -> DirectDatabase {
        guard env["HOLD_MAINT"] != nil, let port = env["MAINT_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_MAINT / MAINT_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "Maint PG"; d.allowMaintenance = allow
        return d
    }
    private func exec(_ sql: String, user: String = "postgres") async throws {
        let d = try database(user: user)
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func backend(user: String = "postgres") throws -> DirectBackend { DirectBackend(db: try database(user: user), password: "x") }

    /// A table with 20,000 rows of which half were deleted (autovacuum is off for it, so the dead rows stay), and two indexes.
    override func setUp() async throws {
        _ = try database()
        ChangeLogStore.shared.clear()
        try? await exec("DROP ROLE IF EXISTS mt_other")
        try await exec("DROP TABLE IF EXISTS mt_a")
        try await exec("CREATE TABLE mt_a (id int PRIMARY KEY, pad text) WITH (autovacuum_enabled = false)")
        try await exec("CREATE INDEX mt_a_pad ON mt_a (pad)")
        try await exec("INSERT INTO mt_a SELECT g, repeat('x', 100) FROM generate_series(1, 20000) g")
        try await exec("DELETE FROM mt_a WHERE id % 2 = 0")
        try await exec("CREATE ROLE mt_other LOGIN")
        try await waitForDeadRows()
    }
    override func tearDown() async throws {
        guard env["HOLD_MAINT"] != nil else { return }
        try? await exec("DROP TABLE IF EXISTS mt_a")
        try? await exec("DROP ROLE IF EXISTS mt_other")
        ChangeLogStore.shared.clear()
    }

    private func waitForDeadRows() async throws {
        for _ in 0 ..< 40 {
            if let t = try await table(), (t.deadTuples ?? 0) >= 9_000 { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
    private func table(user: String = "postgres") async throws -> PGTableInfo? {
        try await backend(user: user).maintenanceTables().first { $0.id == "public.mt_a" }
    }
    private struct Missing: Error {}
    private func need(user: String = "postgres") async throws -> PGTableInfo {
        guard let t = try await table(user: user) else { throw Missing() }
        return t
    }
    private func plan(_ a: MaintenanceAction, _ t: PGTableInfo?) throws -> MaintenancePlan {
        guard case let .success(p) = Maintenance.plan(a, table: t) else { throw XCTSkip("plan refused") }
        return p
    }

    // MARK: the list

    func testTheTableIsListedWithItsDeadRowsAndNeedsAVacuum() async throws {
        let t = try await need()
        XCTAssertEqual(t.kind, "r"); XCTAssertEqual(t.owner, "postgres"); XCTAssertTrue(t.canMaintain)
        XCTAssertGreaterThanOrEqual(t.deadTuples ?? 0, 9_000); XCTAssertEqual(t.liveTuples, 10_000)
        XCTAssertTrue(t.needsVacuum)
        XCTAssertEqual(t.indexCount, 2); XCTAssertEqual(t.indexFiles.count, 2)
        XCTAssertGreaterThan(t.heapBytes, 1_000_000); XCTAssertGreaterThan(t.indexBytes, 100_000)
        XCTAssertNil(t.lastVacuum)
        let all = try await backend().maintenanceTables()
        XCTAssertFalse(all.contains { $0.schema == "pg_catalog" || $0.schema == "information_schema" }, "no system catalogs")
        XCTAssertEqual(all.first?.id, "public.mt_a", "the table with the most dead rows is first")
    }

    // MARK: the four actions, read back

    func testVacuumReallyRunsAndTheDeadRowsAreGone() async throws {
        let before = try await need()
        let o = try await backend().runMaintenance(try plan(.vacuum, before))
        XCTAssertTrue(o.verified, o.message)
        XCTAssertTrue(o.message.hasPrefix("Done."), o.message)
        XCTAssertGreaterThanOrEqual(o.before.deadTuples ?? 0, 9_000)
        XCTAssertLessThan(o.after?.deadTuples ?? .max, 100, "the dead rows were cleaned")
        XCTAssertNotNil(o.after?.lastVacuum)
        XCTAssertEqual(o.statement, "VACUUM \"public\".\"mt_a\"")
        let again = try await need()
        XCTAssertFalse(again.needsVacuum)
    }

    func testAnalyzeAndVacuumAnalyze() async throws {
        let before = try await need()
        var o = try await backend().runMaintenance(try plan(.analyze, before))
        XCTAssertTrue(o.verified, o.message); XCTAssertNotNil(o.after?.lastAnalyze)
        XCTAssertNil(o.after?.lastVacuum, "an analyze is not a vacuum")
        let second = try await need()
        o = try await backend().runMaintenance(try plan(.vacuumAnalyze, second))
        XCTAssertTrue(o.verified, o.message)
        XCTAssertNotNil(o.after?.lastVacuum)
    }

    func testReindexConcurrentlyRebuildsEveryIndexAndLeavesNoBrokenOne() async throws {
        let before = try await need()
        let o = try await backend().runMaintenance(try plan(.reindex, before))
        XCTAssertTrue(o.verified, o.message)
        let after = try XCTUnwrap(o.after)
        XCTAssertEqual(after.indexCount, 2)
        XCTAssertTrue(Set(after.indexFiles).isDisjoint(with: Set(before.indexFiles)), "every index is a new file")
        let d = try database()
        let risks = try await PostgresDirect.withConnection(d, password: "x") { conn in await PostgresRisks.read(on: conn) }
        XCTAssertEqual(risks.invalidIndexes, [], "no invalid index is left behind")
        let valid = try await PostgresDirect.withConnection(d, password: "x") { conn in
            try await PostgresDirect.rows(conn, "SELECT count(*)::int AS n FROM pg_index WHERE indrelid = 'mt_a'::regclass AND indisvalid AND indisready").first!["n"].decode(Int.self)
        }
        XCTAssertEqual(valid, 2)
    }

    // MARK: who may, and what happens when the table is locked

    func testAUserWhoDoesNotOwnTheTableIsRefusedBecauseThePostgreSQLWouldOnlyWarn() async throws {
        let theirs = try await need(user: "mt_other")
        XCTAssertFalse(theirs.canMaintain); XCTAssertEqual(theirs.owner, "postgres")
        guard case let .failure(.why(why)) = Maintenance.plan(.vacuum, table: theirs) else { return XCTFail("must be refused") }
        XCTAssertTrue(why.contains("belongs to postgres"), why)
        // the reason for the refusal, shown against the real server: the same statement as the other user raises no error and does nothing
        try await exec("VACUUM \"public\".\"mt_a\"", user: "mt_other")
        let after = try await need()
        XCTAssertNil(after.lastVacuum, "PostgreSQL ran nothing and said nothing: 'Done' would have been a lie")
        XCTAssertGreaterThanOrEqual(after.deadTuples ?? 0, 9_000)
        // and the backend refuses it too, before sending anything
        do { _ = try await backend(user: "mt_other").runMaintenance(MaintenancePlan(action: .vacuum, table: after, statement: "VACUUM \"public\".\"mt_a\"", warnings: [])); XCTFail("refused") }
        catch { XCTAssertTrue("\(error)".contains("Nothing was run"), "\(error)") }
        XCTAssertEqual(ChangeLogStore.shared.count, 0, "a refusal is not an attempt on the database")
    }

    func testALockedTableFailsAtOnceInsteadOfQueuing() async throws {
        let release = Gate()
        let d = try database()
        let holder = Task {
            try? await PostgresDirect.withConnection(d, password: "x") { conn in
                _ = try await PostgresDirect.rows(conn, "BEGIN")
                _ = try await PostgresDirect.rows(conn, "LOCK TABLE mt_a IN ACCESS EXCLUSIVE MODE")
                await release.wait(seconds: 30)
                _ = try? await PostgresDirect.rows(conn, "ROLLBACK")
            }
        }
        defer { Task { await release.open() }; holder.cancel() }
        try await Task.sleep(nanoseconds: 800_000_000)
        // reading the list must not hang behind the lock: it gives up on the exact sizes after 1.5 s and uses the catalog's estimates
        let listStart = Date()
        let before = try await need()
        XCTAssertLessThan(Date().timeIntervalSince(listStart), 6, "the list did not wait for the locked table")
        XCTAssertTrue(before.sizesApproximate, "and says its sizes are estimates")
        XCTAssertEqual(before.id, "public.mt_a"); XCTAssertEqual(before.indexCount, 2)
        let started = Date()
        do { _ = try await backend().runMaintenance(try plan(.vacuum, before)); XCTFail("the table is locked") }
        catch {
            XCTAssertTrue("\(error)".lowercased().contains("lock timeout"), "\(error)")
            XCTAssertTrue("\(error)".contains("Failed: VACUUM") && "\(error)".contains("Nothing was changed") && "\(error)".contains("Connections screen"), "\(error)")
        }
        let took = Date().timeIntervalSince(started)
        XCTAssertLessThan(took, 15, "it gave up after about 5 seconds")
        XCTAssertGreaterThan(took, 4, "and not before the lock timeout")
        let entry = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(entry.outcome, .failed)
        await release.open()
        try await Task.sleep(nanoseconds: 500_000_000)
        let unchanged = try await need()
        XCTAssertNil(unchanged.lastVacuum, "nothing was done")
        XCTAssertFalse(unchanged.sizesApproximate, "and with the lock gone the sizes are exact again")
    }

    /// Found while testing this feature: the Storage screen measures sizes the same way and would have frozen on a locked table for the whole 20 s timeout.
    func testTheStorageScreenAlsoDoesNotHangBehindALockedTable() async throws {
        let release = Gate()
        let d = try database()
        let holder = Task {
            try? await PostgresDirect.withConnection(d, password: "x") { conn in
                _ = try await PostgresDirect.rows(conn, "BEGIN")
                _ = try await PostgresDirect.rows(conn, "LOCK TABLE mt_a IN ACCESS EXCLUSIVE MODE")
                await release.wait(seconds: 30)
                _ = try? await PostgresDirect.rows(conn, "ROLLBACK")
            }
        }
        defer { Task { await release.open() }; holder.cancel() }
        try await Task.sleep(nanoseconds: 800_000_000)
        let started = Date()
        do { _ = try await PostgresStorage.load(d, password: "x"); XCTFail("a table is locked") }
        catch { XCTAssertTrue("\(error)".contains("locked right now"), "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "it gave up after about 3 seconds, not 20")
        await release.open()
        try await Task.sleep(nanoseconds: 500_000_000)
        let ok = try await PostgresStorage.load(d, password: "x")
        XCTAssertTrue(ok.tables.contains { $0.table == "mt_a" }, "and works again once the lock is gone")
    }

    // MARK: the log, the gate, the check

    func testARunIsRecordedWithTheExactStatement() async throws {
        let before = try await need()
        _ = try await backend().runMaintenance(try plan(.analyze, before))
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(e.kind, .maintenance); XCTAssertEqual(e.outcome, .done)
        XCTAssertEqual(e.title, "ANALYZE public.mt_a")
        XCTAssertEqual(e.sql, ["ANALYZE \"public\".\"mt_a\";"])
        XCTAssertTrue(e.detail?.hasPrefix("Done.") == true, e.detail ?? "nil")
    }

    func testATableThatIsGoneIsNotRunAndNotRecorded() async throws {
        let before = try await need()
        let p = try plan(.vacuum, before)
        try await exec("DROP TABLE mt_a")
        do { _ = try await backend().runMaintenance(p); XCTFail("gone") } catch { XCTAssertTrue("\(error)".contains("not found"), "\(error)") }
        XCTAssertEqual(ChangeLogStore.shared.count, 0)
        let none = try await backend().maintenanceCheck(schema: "public", name: "mt_a")
        XCTAssertNil(none)
    }

    func testTheCheckChangesNothing() async throws {
        let a = try await backend().maintenanceCheck(schema: "public", name: "mt_a")
        let b = try await backend().maintenanceCheck(schema: "public", name: "mt_a")
        XCTAssertEqual(a, b)
        XCTAssertNil(a?.lastVacuum); XCTAssertNil(a?.lastAnalyze)
        XCTAssertEqual(ChangeLogStore.shared.count, 0)
    }

    func testTheBackendRefusesWhenTheSwitchIsOffOrTheDatabaseIsOracle() async throws {
        var d = try database(allow: false)
        do { _ = try await DirectBackend(db: d, password: "x").maintenanceTables(); XCTFail("off") } catch { XCTAssertTrue("\(error)".contains("switched off"), "\(error)") }
        d.allowMaintenance = true; d.kind = .oracle
        do { _ = try await DirectBackend(db: d, password: "x").maintenanceTables(); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}

private actor Gate {
    private var isOpen = false
    func open() { isOpen = true }
    func wait(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !isOpen && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}
