import XCTest
import PostgresNIO
@testable import MobileDBA

/// F44: comparing two snapshots of the statement counters, the store, and the same against real servers (TEST_RUNNER_HOLD_QCH=1, QCH_PORT: a server started with
/// shared_preload_libraries = 'pg_stat_statements'; trust authentication): PostgreSQL 15, 17 and 18.
final class QueryChangesTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func stat(_ id: String, calls: Int64, totalMs: Double, text: String? = nil) -> QueryStat { QueryStat(id: id, text: text ?? "SELECT \(id)", calls: calls, totalMs: totalMs, rows: calls) }
    private func snap(_ hoursAgo: Double, _ stats: [QueryStat], capped: Bool = false, reset: Date? = nil) -> QuerySnapshot {
        QuerySnapshot(time: t0.addingTimeInterval(-hoursAgo * 3600), statsReset: reset, stats: stats, capped: capped)
    }

    // MARK: the comparison

    func testAStatementThatGotSlowerIsFoundWithHowMuchAndTheOthersAreNot() {
        let base = snap(24, [stat("a", calls: 1_000, totalMs: 2_000), stat("b", calls: 1_000, totalMs: 5_000), stat("c", calls: 100, totalMs: 100_000)])
        let now = snap(0, [stat("a", calls: 1_500, totalMs: 2_000 + 500 * 25), stat("b", calls: 2_000, totalMs: 10_000), stat("c", calls: 150, totalMs: 150_000)])
        let r = QueryChanges.compare(now: now, base: base)
        XCTAssertFalse(r.statisticsReset)
        XCTAssertEqual(r.slower.map(\.id), ["a"], "a: mean 2 ms before, 25 ms in the window; b stays at 5 ms; c is as slow as it always was")
        let a = r.slower[0]
        XCTAssertEqual(a.baseMeanMs ?? 0, 2, accuracy: 0.001); XCTAssertEqual(a.windowMeanMs, 25, accuracy: 0.001); XCTAssertEqual(a.factor ?? 0, 12.5, accuracy: 0.001)
        XCTAssertEqual(a.windowCalls, 500)
        XCTAssertEqual(r.windowSeconds, 86_400, accuracy: 1)
    }

    func testSlowerNeedsBothARealFactorAndARealGapAndEnoughCalls() {
        func slower(_ c0: Int64, _ t0ms: Double, _ c1: Int64, _ t1ms: Double) -> Int {
            QueryChanges.compare(now: snap(0, [stat("q", calls: c1, totalMs: t1ms)]), base: snap(24, [stat("q", calls: c0, totalMs: t0ms)])).slower.count
        }
        XCTAssertEqual(slower(1_000, 1_000, 1_100, 1_000 + 100 * 3), 0, "1 ms to 3 ms is 3x but only a 2 ms gap: under the 5 ms floor")
        XCTAssertEqual(slower(1_000, 5_000, 1_100, 5_000 + 100 * 20), 1, "5 ms to 20 ms")
        XCTAssertEqual(slower(1_000, 10_000, 1_100, 10_000 + 100 * 30), 1, "10 ms to 30 ms")
        XCTAssertEqual(slower(1_000, 1_000, 1_100, 1_000 + 100 * 1.5), 0, "1 ms to 1.5 ms: not 2x")
        XCTAssertEqual(slower(1_000, 100_000, 1_100, 100_000 + 100 * 150), 0, "100 ms to 150 ms: not 2x")
        XCTAssertEqual(slower(1_000, 100, 1_010, 100 + 10 * 50), 0, "ten calls in the window say nothing")
        XCTAssertEqual(slower(10, 100, 100, 100 + 90 * 50), 0, "a baseline of ten calls says nothing")
    }

    func testANewExpensiveStatementAndTheRuleThatItMustBeNew() {
        let base = snap(24, [stat("old", calls: 1_000, totalMs: 10_000)])
        let now = snap(0, [stat("old", calls: 2_000, totalMs: 20_000), stat("heavy", calls: 40, totalMs: 8_000, text: "SELECT heavy"), stat("tiny", calls: 3, totalMs: 12)])
        let r = QueryChanges.compare(now: now, base: base)
        XCTAssertEqual(r.new.map(\.id), ["heavy"], "8 s that were not there before; the 12 ms one is not worth a line")
        XCTAssertEqual(r.new[0].share, 8_000.0 / 18_012.0, accuracy: 0.001)
        // an earlier snapshot that was already full cannot say a statement is new: it may have been below the cut
        let capped = QueryChanges.compare(now: now, base: snap(24, [stat("old", calls: 1_000, totalMs: 10_000)], capped: true))
        XCTAssertTrue(capped.new.isEmpty, "the earlier list was cut at its capacity")
        XCTAssertFalse(capped.top.contains { $0.id == "heavy" })
    }

    func testWhereTheTimeWentInTheWindowNotSinceTheServerStarted() {
        let base = snap(24, [stat("legacy", calls: 1_000_000, totalMs: 9_000_000), stat("hot", calls: 100, totalMs: 100)])
        let now = snap(0, [stat("legacy", calls: 1_000_100, totalMs: 9_000_100), stat("hot", calls: 50_100, totalMs: 100 + 50_000 * 2)])
        let r = QueryChanges.compare(now: now, base: base)
        XCTAssertEqual(r.top.first?.id, "hot", "over the whole life `legacy` dominates; in this window `hot` does")
        XCTAssertEqual(r.top[0].share, 100_000.0 / 100_100.0, accuracy: 0.001)
        XCTAssertEqual(r.totalMs, 100_100, accuracy: 0.001)
        XCTAssertLessThanOrEqual(r.top.count, 10)
    }

    func testAResetInBetweenMeansNothingToCompare() {
        let base = snap(24, [stat("a", calls: 1_000, totalMs: 2_000)], reset: t0.addingTimeInterval(-90 * 86_400))
        XCTAssertTrue(QueryChanges.compare(now: snap(0, [stat("a", calls: 50, totalMs: 100)], reset: t0.addingTimeInterval(-3_600)), base: base).statisticsReset, "the reset time changed")
        XCTAssertTrue(QueryChanges.compare(now: snap(0, [stat("a", calls: 50, totalMs: 100)], reset: nil), base: snap(24, [stat("a", calls: 1_000, totalMs: 2_000)])).statisticsReset, "the counters went backwards with no reset time to say so")
        XCTAssertTrue(QueryChanges.compare(now: snap(0, [stat("a", calls: 50, totalMs: 100)], reset: t0.addingTimeInterval(-3_600)), base: snap(24, [stat("a", calls: 1_000, totalMs: 2_000)], reset: nil)).statisticsReset, "reset after the baseline")
        XCTAssertFalse(QueryChanges.compare(now: snap(0, [stat("a", calls: 1_100, totalMs: 2_200)], reset: base.statsReset), base: base).statisticsReset)
    }

    func testTheTimesInWords() {
        XCTAssertEqual(QueryChanges.ms(0.456), "0.46 ms"); XCTAssertEqual(QueryChanges.ms(25), "25 ms"); XCTAssertEqual(QueryChanges.ms(1_500), "1.5 s"); XCTAssertEqual(QueryChanges.ms(90_000), "1.5 min")
    }

    // MARK: the store

    @MainActor private func tempStore(spacing: TimeInterval = QuerySnapshotStore.minSpacing) -> (QuerySnapshotStore, URL, UserDefaults, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qs-\(UUID().uuidString)"); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "qs-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        let url = dir.appendingPathComponent("query-snapshots.json")
        return (QuerySnapshotStore(url: url, defaults: d, spacing: spacing), url, d, suite)
    }

    @MainActor func testTheStoreKeepsFewAndSpacedAndOldOnesGoAndItSurvivesARestart() async throws {
        let (store, url, d, suite) = tempStore()
        defer { d.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = UUID(); let now = Date()
        func s(_ ago: TimeInterval) -> QuerySnapshot { QuerySnapshot(time: now.addingTimeInterval(-ago), statsReset: nil, stats: [QueryStat(id: "a", text: "SELECT 1", calls: 1, totalMs: 1, rows: 1)], capped: false) }
        XCTAssertTrue(store.isDue(id, now: now))
        XCTAssertTrue(store.record(s(20 * 3600), for: id)); XCTAssertTrue(store.record(s(10 * 3600), for: id)); XCTAssertTrue(store.record(s(0), for: id))
        XCTAssertFalse(store.record(s(0), for: id), "too close to the last one")
        XCTAssertTrue(store.record(s(0), for: id, force: true), "a snapshot the user asked for is kept")
        XCTAssertEqual(store.snapshots(id).count, 4)
        XCTAssertFalse(store.isDue(id, now: now.addingTimeInterval(3_600))); XCTAssertTrue(store.isDue(id, now: now.addingTimeInterval(3 * 3_600 + 1)))
        for k in 1 ... 12 { store.record(s(Double(k) * -4 * 3600), for: id) }            // more than the cap, in the future of the others
        XCTAssertLessThanOrEqual(store.snapshots(id).count, QuerySnapshotStore.maxSnapshots)
        XCTAssertTrue(store.record(QuerySnapshot(time: now.addingTimeInterval(-30 * 86_400), statsReset: nil, stats: [], capped: false), for: UUID(), force: true))
        try await Task.sleep(nanoseconds: 500_000_000)
        let again = QuerySnapshotStore(url: url, defaults: d)
        XCTAssertEqual(again.snapshots(id).count, store.snapshots(id).count)
        XCTAssertEqual(again.snapshots(id).last?.stats.first?.text, "SELECT 1")
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        store.remove(id); XCTAssertTrue(store.snapshots(id).isEmpty)
        d.set(false, forKey: QuerySnapshotStore.enabledKey)
        XCTAssertFalse(store.record(s(0), for: id), "switched off: nothing is kept"); XCTAssertFalse(store.isDue(id))
    }

    @MainActor func testTheBaselineIsTheOldestOneThatIsOldEnoughElseTheOldestThereIs() {
        let now = Date()
        func s(_ h: Double) -> QuerySnapshot { QuerySnapshot(time: now.addingTimeInterval(-h * 3600), statsReset: nil, stats: [], capped: false) }
        let list = [s(30), s(20), s(10), s(2)]
        XCTAssertEqual(QuerySnapshotStore.baseline(in: list, olderThanHours: 24, now: now)?.time, s(30).time)
        XCTAssertEqual(QuerySnapshotStore.baseline(in: list, olderThanHours: 12, now: now)?.time, s(20).time, "the newest one that is at least 12 hours old")
        XCTAssertEqual(QuerySnapshotStore.baseline(in: list, olderThanHours: 3, now: now)?.time, s(10).time)
        XCTAssertEqual(QuerySnapshotStore.baseline(in: list, olderThanHours: 168, now: now)?.time, s(30).time, "none is a week old: the oldest there is")
        XCTAssertNil(QuerySnapshotStore.baseline(in: [], olderThanHours: 3, now: now))
    }

    @MainActor func testADamagedFileIsAFreshStart() throws {
        let (_, url, d, suite) = tempStore()
        defer { d.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("{ nope".utf8).write(to: url)
        XCTAssertEqual(QuerySnapshotStore(url: url, defaults: d).count, 0)
    }

    // MARK: real servers

    private func database() throws -> DirectDatabase {
        guard env["HOLD_QCH"] != nil, let port = env["QCH_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_QCH / QCH_PORT not set") }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "qch"; return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func snapshot() async throws -> QuerySnapshot { try await DirectBackend(db: try database(), password: "x").querySnapshot() }

    /// 50 executions of `SELECT pg_sleep(x)` (the constant is normalised away, so every x is the same statement).
    private func sleeps(_ seconds: Double, times: Int) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in for _ in 0 ..< times { _ = try await PostgresDirect.rows(conn, "SELECT pg_sleep(\(seconds))") } }
    }

    func testARealStatementThatGotSlowerAndANewHeavyOneAreFoundByTwoRealSnapshots() async throws {
        _ = try database()
        try await exec("CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
        try await exec("SELECT pg_stat_statements_reset()")
        try await sleeps(0.002, times: 40)                      // the baseline: about 2 ms a call
        let base = try await snapshot()
        XCTAssertFalse(base.stats.isEmpty)
        XCTAssertFalse(base.stats.contains { $0.text.contains("pg_stat_statements") }, "the app's own monitoring queries are left out")
        XCTAssertTrue(base.stats.allSatisfy { $0.text.count <= 160 }, "at most 160 characters of text")
        try await sleeps(0.030, times: 40)                      // the same statement, now about 30 ms a call
        try await exec("SELECT pg_sleep(0.05), 'heavy_new_marker'")
        for _ in 0 ..< 25 { try await exec("SELECT pg_sleep(0.05), 'heavy_new_marker'") }
        let now = try await snapshot()
        var moved = now; moved.time = base.time.addingTimeInterval(3_600 * 24)               // as if a day had passed
        let r = QueryChanges.compare(now: moved, base: base)
        XCTAssertFalse(r.statisticsReset)
        let slow = try XCTUnwrap(r.slower.first { $0.text.contains("pg_sleep($1)") && !$0.text.contains("$2") }, r.slower.map(\.text).joined(separator: "\n"))
        XCTAssertGreaterThan(slow.factor ?? 0, 5, "2 ms to about 30 ms")
        XCTAssertEqual(slow.windowCalls, 40 + 0, "forty calls in the window")
        let heavy = try XCTUnwrap(r.new.first { $0.text.contains("pg_sleep($1), $2") }, "the new statement (its constants are $1 and $2): " + r.new.map(\.text).joined(separator: "\n"))
        XCTAssertGreaterThanOrEqual(heavy.windowCalls, 26)
        XCTAssertEqual(r.top.first?.kind, .time)
        XCTAssertNotNil(base.statsReset ?? now.statsReset, "the server says when the statistics were reset")
    }

    func testAResetOnTheServerBetweenTwoSnapshotsIsRecognised() async throws {
        _ = try database()
        try await exec("CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
        try await sleeps(0.001, times: 30)
        let base = try await snapshot()
        try await exec("SELECT pg_stat_statements_reset()")
        try await sleeps(0.001, times: 5)
        var now = try await snapshot(); now.time = base.time.addingTimeInterval(7_200)
        XCTAssertTrue(QueryChanges.compare(now: now, base: base).statisticsReset, "a real pg_stat_statements_reset() in between")
    }

    func testTheReasonsItCannotBeReadAreTheSameAsTopSql() async throws {
        let d = try database()
        try await exec("DROP EXTENSION IF EXISTS pg_stat_statements")
        defer { Task { try? await self.exec("CREATE EXTENSION IF NOT EXISTS pg_stat_statements") } }
        do { _ = try await DirectBackend(db: d, password: "x").querySnapshot(); XCTFail("not installed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("is not installed in database 'postgres'"), error.localizedDescription) }
        var o = d; o.kind = .oracle
        do { _ = try await DirectBackend(db: o, password: "x").querySnapshot(); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}
