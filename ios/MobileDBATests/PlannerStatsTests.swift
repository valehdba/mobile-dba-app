import XCTest
import PostgresNIO
@testable import MobileDBA

/// F66: the rules (pure) and the real statistics views (TEST_RUNNER_HOLD_PSTATS=1, PSTATS_PORT; trust authentication).
final class PlannerStatsTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-05T12:00:00Z")!
    private func t(_ name: String, rows: Int64 = 50_000, mods: Int64 = 0, analyzed: Date? = nil) -> PGStaleTable { PGStaleTable(schema: "public", table: name, liveRows: rows, modsSinceAnalyze: mods, lastAnalyze: analyzed) }

    func testNothingStaleNothingToSay() { XCTAssertTrue(PlannerStatsRules.findings([], now: now).isEmpty) }
    func testNeverAnalyzedTablesAreNamedBiggestFirst() {
        let f = PlannerStatsRules.findings([t("small", rows: 12_000), t("big", rows: 9_000_000), t("mid", rows: 400_000), t("another", rows: 20_000)], now: now)
        XCTAssertEqual(f.count, 1); XCTAssertEqual(f[0].severity, .warning)
        XCTAssertTrue(f[0].text.contains("4 tables public.big, public.mid, public.another and 1 more have never been analyzed"), f[0].text); XCTAssertTrue(f[0].text.contains("9.0M rows") || f[0].text.contains("rows in the biggest"), f[0].text)
    }
    func testStaleTablesNameTheWorstWithItsNumbers() {
        let f = PlannerStatsRules.findings([t("a", rows: 100_000, mods: 40_000, analyzed: now.addingTimeInterval(-3 * 86_400)), t("b", rows: 50_000, mods: 90_000, analyzed: now.addingTimeInterval(-2 * 86_400))], now: now)
        XCTAssertEqual(f.count, 1); XCTAssertTrue(f[0].text.contains("2 tables public.b, public.a changed a lot"), f[0].text); XCTAssertTrue(f[0].text.contains("last analyzed 2d"), f[0].text)
    }
    func testBothKindsGiveTwoLinesAndOneTableNeverCountsTwice() {
        XCTAssertEqual(PlannerStatsRules.findings([t("n"), t("s", mods: 80_000, analyzed: now.addingTimeInterval(-86_400 * 2))], now: now).count, 2)
        XCTAssertEqual(PlannerStatsRules.findings([t("n", mods: 80_000)], now: now).count, 1, "a never analyzed table is only the first kind")
    }
    func testTheStatementQuotesTheNames() {
        XCTAssertEqual(PGStaleTable(schema: "My\"S", table: "o'x t", liveRows: 1, modsSinceAnalyze: 0, lastAnalyze: nil).statement, "ANALYZE \"My\"\"S\".\"o'x t\";")
    }
    func testTheQueryTakesTheStaleHoursButNeverANegativeOne() {
        XCTAssertTrue(PostgresDirect.staleStatisticsSQL(staleHours: 24).contains("interval '24 hours'")); XCTAssertTrue(PostgresDirect.staleStatisticsSQL(staleHours: -5).contains("interval '0 hours'"))
    }

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_PSTATS"] != nil, let port = env["PSTATS_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_PSTATS / PSTATS_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "pstats"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let names = ["ps_never", "ps_fresh", "ps_stale", "ps_small"]
    private func cleanUp() async { guard env["HOLD_PSTATS"] != nil else { return }; for n in names { try? await exec("DROP TABLE IF EXISTS \(n)") } }
    override func tearDown() async throws { await cleanUp() }

    func testRealStatisticsTellNeverAnalyzedFromStaleFromFresh() async throws {
        let d = try database(); await cleanUp()
        for n in ["ps_never", "ps_fresh", "ps_stale"] { try await exec("CREATE TABLE \(n) (id int, v int) WITH (autovacuum_enabled = false)"); try await exec("INSERT INTO \(n) SELECT g, g FROM generate_series(1, 50000) g") }
        try await exec("CREATE TABLE ps_small (id int) WITH (autovacuum_enabled = false)"); try await exec("INSERT INTO ps_small SELECT g FROM generate_series(1, 500) g")
        try await exec("ANALYZE ps_fresh"); try await exec("ANALYZE ps_stale"); try await exec("UPDATE ps_stale SET v = v + 1 WHERE id <= 30000")
        var found: [PGStaleTable] = []
        for _ in 0 ..< 20 {                                         // the counters reach the statistics views a moment later
            found = try await PostgresDirect.staleStatistics(d, password: "x", staleHours: 0).filter { $0.table.hasPrefix("ps_") }
            if found.contains(where: { $0.table == "ps_stale" }) && found.contains(where: { $0.table == "ps_never" }) { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        func byName(_ n: String) -> PGStaleTable? { found.first { $0.table == n } }
        XCTAssertTrue(byName("ps_never")?.neverAnalyzed ?? false, "never analyzed: \(found.map(\.table))")
        XCTAssertNotNil(byName("ps_stale")); XCTAssertGreaterThanOrEqual(byName("ps_stale")?.modsSinceAnalyze ?? 0, 30000); XCTAssertNotNil(byName("ps_stale")?.lastAnalyze)
        XCTAssertNil(byName("ps_fresh"), "analyzed and untouched"); XCTAssertNil(byName("ps_small"), "under 10,000 rows is not worth a line")
        // with the real one-day limit the stale one is not stale yet, the never-analyzed one still is
        let strict = try await PostgresDirect.staleStatistics(d, password: "x").filter { $0.table.hasPrefix("ps_") }
        XCTAssertEqual(Set(strict.map(\.table)), ["ps_never"])
        XCTAssertEqual(PlannerStatsRules.findings(found).count, 2)
        try await exec("ANALYZE ps_never")
        let after = try await PostgresDirect.staleStatistics(d, password: "x").filter { $0.table.hasPrefix("ps_") }
        XCTAssertTrue(after.isEmpty, "analyzed: gone")
    }
}
