import XCTest
import PostgresNIO
@testable import MobileDBA

/// F68: deadlocks between two samples (pure), the finding in the dot, and the real counter (TEST_RUNNER_HOLD_DLTREND=1, DLTREND_PORT; trust authentication).
final class DeadlockTrendTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func s(_ minutes: Double, _ d: Int64?) -> MetricSample { var x = MetricSample(time: t0.addingTimeInterval(minutes * 60)); x.deadlocks = d; return x }

    func testTheChangeOfTheCounterIsTheNumberOfDeadlocks() {
        XCTAssertEqual(History.deadlocks(in: [s(0, 10), s(10, 10), s(20, 13), s(30, 14)]), 4)
        XCTAssertEqual(History.deadlocks(in: [s(0, 10)]), 0, "one sample says nothing"); XCTAssertEqual(History.deadlocks(in: []), 0)
    }
    func testAResetOfTheCounterCountsWhatItShowsAfterwards() {
        XCTAssertEqual(History.deadlocks(in: [s(0, 100), s(10, 103), s(20, 2), s(30, 2)]), 3 + 2, "after a restart the new count is all new")
    }
    func testSamplesWithoutTheCounterAreSkipped() {
        XCTAssertEqual(History.deadlocks(in: [s(0, 5), s(10, nil), s(20, 7)]), 2)
    }
    func testTheKeyIsKeptInTheSampleFile() throws {
        let data = try JSONEncoder().encode(s(0, 42))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"k\":42"))
        XCTAssertNil(try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":0}"#.utf8)).deadlocks, "files written before this version still read")
    }

    @MainActor func testTheDotShowsDeadlocksOfTheLastDayOnly() throws {
        let suite = "dl-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!; defer { d.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(url: dir.appendingPathComponent("h.json"), defaults: d)
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"
        let healthy = DatabaseStatus(kind: .checked, issues: [], checkedAt: Date())
        let now = Date()
        func rec(_ hoursAgo: Double, _ n: Int64) { var x = MetricSample(time: now.addingTimeInterval(-hoursAgo * 3600)); x.deadlocks = n; store.record(x, for: db.id) }
        rec(30, 10); rec(2, 10); rec(0.5, 10)
        XCTAssertEqual(store.withForecast(healthy, for: db).level, .healthy, "no change in the last day")
        rec(0.2, 12)
        let w = store.withForecast(healthy, for: db)
        XCTAssertEqual(w.level, .warning); XCTAssertTrue(w.summary.contains("2 deadlocks in the last 24 hours"), w.summary)
        rec(0.1, 40)
        XCTAssertEqual(store.withForecast(healthy, for: db).level, .critical, "30 deadlocks in a day")
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    override func tearDown() async throws {
        guard env["HOLD_DLTREND"] != nil, let port = env["DLTREND_PORT"].flatMap(Int.init) else { return }
        var admin = DirectDatabase(); admin.kind = .postgres; admin.host = "127.0.0.1"; admin.port = port; admin.database = "postgres"; admin.username = "postgres"
        try? await PostgresDirect.withConnection(admin, password: "x") { c in _ = try await PostgresDirect.rows(c, "DROP DATABASE IF EXISTS dl_test WITH (FORCE)") }
    }

    func testARealDeadlockIsSeenBetweenTwoSamples() async throws {
        guard env["HOLD_DLTREND"] != nil, let port = env["DLTREND_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_DLTREND / DLTREND_PORT not set") }
        var admin = DirectDatabase(); admin.kind = .postgres; admin.host = "127.0.0.1"; admin.port = port; admin.database = "postgres"; admin.username = "postgres"; admin.name = "dl"
        func exec(_ d: DirectDatabase, _ sql: String) async throws { try await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
        try await exec(admin, "DROP DATABASE IF EXISTS dl_test WITH (FORCE)"); try await exec(admin, "CREATE DATABASE dl_test")
        var ds = admin; ds.database = "dl_test"
        try await exec(ds, "CREATE TABLE ta (id int PRIMARY KEY, v int)"); try await exec(ds, "CREATE TABLE tb (id int PRIMARY KEY, v int)"); try await exec(ds, "INSERT INTO ta VALUES (1, 0)"); try await exec(ds, "INSERT INTO tb VALUES (1, 0)")
        let backend = DirectBackend(db: admin, password: "x")
        let before = try await backend.metricSample()
        XCTAssertNotNil(before.deadlocks)
        async let one: Void = { try? await PostgresDirect.withConnection(ds, password: "x") { c in
            _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "UPDATE ta SET v = 1 WHERE id = 1"); try await Task.sleep(nanoseconds: 700_000_000)
            _ = try await PostgresDirect.rows(c, "UPDATE tb SET v = 1 WHERE id = 1"); _ = try await PostgresDirect.rows(c, "COMMIT") } }()
        async let two: Void = { try? await PostgresDirect.withConnection(ds, password: "x") { c in
            _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "UPDATE tb SET v = 2 WHERE id = 1"); try await Task.sleep(nanoseconds: 700_000_000)
            _ = try await PostgresDirect.rows(c, "UPDATE ta SET v = 2 WHERE id = 1"); _ = try await PostgresDirect.rows(c, "COMMIT") } }()
        _ = await (one, two)
        var after = before
        for _ in 0 ..< 30 { after = try await backend.metricSample(); if (after.deadlocks ?? 0) > (before.deadlocks ?? 0) { break }; try await Task.sleep(nanoseconds: 500_000_000) }
        XCTAssertGreaterThanOrEqual(History.deadlocks(in: [before, after]), 1, "before \(String(describing: before.deadlocks)) after \(String(describing: after.deadlocks))")
    }
}
