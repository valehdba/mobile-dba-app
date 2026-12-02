import XCTest
import PostgresNIO
@testable import MobileDBA

/// F37 against a real PostgreSQL with autovacuum_naptime = 1s (TEST_RUNNER_HOLD_AV=1, AV_PORT; trust authentication): real workers (a slow one, and an emergency
/// one made by letting a table's transaction IDs age past its own freeze limit), tables autovacuum is switched off for, and the age series.
final class AutovacuumIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database() throws -> DirectDatabase {
        guard env["HOLD_AV"] != nil, let port = env["AV_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_AV / AV_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "av"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func report() async throws -> AutovacuumReport { try await DirectBackend(db: try database(), password: "x").autovacuum() }
    private let tables = ["av_off", "av_small", "av_slow", "av_wrap", "av_toast"]

    override func setUp() async throws {
        _ = try database()
        try await stopWorkers()
        for t in tables { try await exec("DROP TABLE IF EXISTS \(t)") }
    }
    override func tearDown() async throws {
        guard env["HOLD_AV"] != nil else { return }
        for t in tables { try? await exec("ALTER TABLE IF EXISTS \(t) SET (autovacuum_freeze_max_age = 2000000000, autovacuum_enabled = false)") }
        try? await stopWorkers()
        for t in tables { try? await exec("DROP TABLE IF EXISTS \(t)") }
    }

    private func stopWorkers() async throws {
        for _ in 0 ..< 5 {
            try await exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE backend_type = 'autovacuum worker'")
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    // MARK: settings and ages

    func testTheSettingsAndTheOldestTablesAreRead() async throws {
        try await exec("CREATE TABLE av_toast (id int, body text)")
        try await exec("INSERT INTO av_toast SELECT g, repeat(md5(g::text), 200) FROM generate_series(1, 200) g")
        let r = try await report()
        XCTAssertTrue(r.settings.enabled); XCTAssertEqual(r.settings.naptimeSeconds, 1); XCTAssertEqual(r.settings.maxWorkers, 3)
        XCTAssertEqual(r.settings.freezeMaxAge, 200_000_000)
        XCTAssertFalse(r.oldest.isEmpty)
        XCTAssertEqual(r.oldest.map(\.xidAge), r.oldest.map(\.xidAge).sorted(by: >), "oldest first")
        XCTAssertTrue(r.oldest.allSatisfy { $0.schema != "pg_catalog" && $0.schema != "information_schema" })
        XCTAssertTrue(r.oldest.contains { $0.table == "av_toast" && !$0.isToast }, "the table")
        XCTAssertTrue(r.oldest.contains { $0.table == "av_toast" && $0.isToast }, "and its toast table under the same name, marked")
        XCTAssertFalse(r.oldest.contains { $0.table.hasPrefix("pg_toast_") }, "never a bare toast table name")
        XCTAssertNotNil(r.databaseXidAge)
    }

    func testTheSampleCarriesTheAgeTheServerReports() async throws {
        let d = try database()
        let s = try await PostgresDirect.metricSample(d, password: "x")
        let reported = try await PostgresDirect.withConnection(d, password: "x") { conn in
            try await PostgresDirect.rows(conn, "SELECT max(age(datfrozenxid))::int8 AS a FROM pg_database WHERE datallowconn").first!["a"].decode(Int64.self)
        }
        XCTAssertEqual(Double(try XCTUnwrap(s.xidAge)), Double(reported), accuracy: 100)
    }

    // MARK: behind

    func testATableAutovacuumIsSwitchedOffForIsListedAndASmallOneIsNot() async throws {
        try await exec("CREATE TABLE av_off (id int PRIMARY KEY, pad text) WITH (autovacuum_enabled = false)")
        try await exec("INSERT INTO av_off SELECT g, repeat('x', 50) FROM generate_series(1, 40000) g")
        try await exec("DELETE FROM av_off WHERE id % 2 = 0")
        try await exec("CREATE TABLE av_small (id int) WITH (autovacuum_enabled = false)")
        try await exec("INSERT INTO av_small SELECT g FROM generate_series(1, 800) g")
        try await exec("DELETE FROM av_small")
        var behind: [AutovacuumBehind] = []
        for _ in 0 ..< 40 {
            behind = try await report().behind
            if behind.contains(where: { $0.table == "av_off" }) { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        let off = try XCTUnwrap(behind.first { $0.table == "av_off" })
        XCTAssertTrue(off.autovacuumDisabled)
        XCTAssertGreaterThanOrEqual(off.deadTuples, 19_000)
        XCTAssertNil(off.lastAutovacuum)
        XCTAssertFalse(behind.contains { $0.table == "av_small" }, "800 dead rows is under 1,000: not worth a line")
        let f = Autovacuum.findings(try await report())
        XCTAssertTrue(f.contains { $0.text.hasPrefix("public.av_off") && $0.text.contains("autovacuum is switched off for this table") }, f.map(\.text).joined(separator: "\n"))
    }

    // MARK: workers, real ones

    /// A table that autovacuum picks up at once and then works on slowly.
    private func slowTable(_ name: String, wraparound: Bool) async throws {
        let opts = wraparound
            ? "autovacuum_freeze_max_age = 100000, autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1, autovacuum_vacuum_threshold = 1000000000, autovacuum_vacuum_insert_threshold = -1, autovacuum_analyze_threshold = 1000000000"
            : "autovacuum_vacuum_threshold = 10, autovacuum_vacuum_scale_factor = 0, autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1"
        try await exec("CREATE TABLE \(name) (id int PRIMARY KEY, pad text) WITH (\(opts))")
        try await exec("INSERT INTO \(name) SELECT g, repeat('x', 100) FROM generate_series(1, 30000) g")
        if wraparound {
            try await exec("DO $$ BEGIN FOR i IN 1..150000 LOOP PERFORM txid_current(); COMMIT; END LOOP; END $$")
        } else {
            try await exec("DELETE FROM \(name) WHERE id % 2 = 0")
        }
    }

    private func waitForWorker(_ table: String, seconds: Int = 40) async throws -> AutovacuumWorker? {
        for _ in 0 ..< seconds * 2 {
            if let w = try await report().workers.first(where: { $0.table == "public.\(table)" }) { return w }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    func testARunningAutovacuumIsSeenWithItsTableAndProgress() async throws {
        try await slowTable("av_slow", wraparound: false)
        let w = try await waitForWorker("av_slow")
        let worker = try XCTUnwrap(w, "no autovacuum worker showed up for av_slow")
        XCTAssertEqual(worker.table, "public.av_slow")
        XCTAssertTrue(worker.operation.hasPrefix("VACUUM")); XCTAssertFalse(worker.toPreventWraparound)
        XCTAssertNotNil(worker.runningSeconds)
        let jobs = try await DirectBackend(db: try database(), password: "x").jobProgress()
        XCTAssertTrue(jobs.contains { $0.kind.hasPrefix("Autovacuum") && ($0.object ?? "").contains("av_slow") }, "the same worker is in Job progress")
    }

    func testAnEmergencyAutovacuumIsToldApartAndExplained() async throws {
        try await slowTable("av_wrap", wraparound: true)
        let w = try await waitForWorker("av_wrap", seconds: 60)
        let worker = try XCTUnwrap(w, "no emergency autovacuum showed up for av_wrap")
        XCTAssertTrue(worker.toPreventWraparound, "its query says: to prevent wraparound")
        let r = try await report()
        let f = Autovacuum.findings(r)
        XCTAssertTrue(f.contains { $0.text.contains("running to prevent wraparound") && $0.text.contains("av_wrap") }, f.map(\.text).joined(separator: "\n"))
        let wrapAge = try XCTUnwrap(r.oldest.first { $0.table == "av_wrap" && !$0.isToast }?.xidAge)
        XCTAssertGreaterThan(wrapAge, 100_000, "the table really is past its own freeze limit")
    }
}
