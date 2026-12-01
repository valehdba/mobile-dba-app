import XCTest
@testable import MobileDBA

final class PostgresStorageTests: XCTestCase {
    private func table(_ n: String, live: Int64?, dead: Int64?, total: Int64 = 1000) -> PGSizedTable {
        PGSizedTable(schema: "public", table: n, totalBytes: total, tableBytes: total / 2, indexBytes: total / 2, live: live, dead: dead, lastVacuum: nil)
    }

    func testDeadFractionHandlesMissingAndEmptyStats() {
        XCTAssertNil(table("a", live: nil, dead: nil).deadFraction)
        XCTAssertNil(table("a", live: 0, dead: 0).deadFraction)
        XCTAssertEqual(table("a", live: 75, dead: 25).deadFraction!, 0.25, accuracy: 1e-9)
    }

    func testNeedVacuumNeedsBothAShareAndAnAbsoluteNumber() {
        let tables = [table("big-clean", live: 1_000_000, dead: 5_000),          // 0.5 %: fine
                      table("small-dirty", live: 10, dead: 90),                  // 90 % but only 90 rows
                      table("worst", live: 10_000, dead: 20_000),
                      table("bad", live: 5_000, dead: 1_500),
                      table("no-stats", live: nil, dead: nil)]
        XCTAssertEqual(StorageRules.needVacuum(tables).map(\.table), ["worst", "bad"], "worst first, noise excluded")
        XCTAssertTrue(StorageRules.needVacuum([]).isEmpty)
    }

    func testUnusedIndexCandidates() {
        XCTAssertTrue(StorageRules.isUnusedCandidate(scans: 0, bytes: 5 << 20, unique: false, primary: false))
        XCTAssertFalse(StorageRules.isUnusedCandidate(scans: 1, bytes: 5 << 20, unique: false, primary: false), "scanned once: used")
        XCTAssertFalse(StorageRules.isUnusedCandidate(scans: 0, bytes: 5 << 20, unique: true, primary: false), "enforces a constraint")
        XCTAssertFalse(StorageRules.isUnusedCandidate(scans: 0, bytes: 5 << 20, unique: false, primary: true))
        XCTAssertFalse(StorageRules.isUnusedCandidate(scans: 0, bytes: 100, unique: false, primary: false), "too small to matter")
    }

    func testStatsNoteWarnsWhenStatisticsAreYoungOrUnknown() {
        let now = Date()
        XCTAssertTrue(StorageRules.statsNote(since: nil, now: now).contains("Unknown"))
        XCTAssertTrue(StorageRules.statsNote(since: now.addingTimeInterval(-86400), now: now).contains("1 day ago"))
        XCTAssertTrue(StorageRules.statsNote(since: now.addingTimeInterval(-30 * 86400), now: now).contains("30 days"))
    }

    func testShareIsClamped() {
        XCTAssertEqual(StorageRules.share(50, of: 100), 0.5)
        XCTAssertEqual(StorageRules.share(5, of: 0), 0)
        XCTAssertEqual(StorageRules.share(500, of: 100), 1)
        XCTAssertEqual(StorageRules.unusedTotal([PGUnusedIndex(schema: "s", table: "t", index: "i", bytes: 7, scans: 0)]), 7)
    }

    // MARK: a real server: needs DIRECT_PG_* and the objects from scripts' storage fixture (see the test's SQL)

    func testRealServerReportsSizesDeadRowsAndUnusedIndexes() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["DIRECT_PG_HOST"], env["STORAGE_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_*, STORAGE_FIXTURE not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"] ?? "postgres"; db.username = env["DIRECT_PG_USER"] ?? "postgres"
        let s = try await PostgresStorage.load(db, password: env["DIRECT_PG_PASSWORD"] ?? "")
        XCTAssertFalse(s.databases.isEmpty)
        XCTAssertEqual(s.databases.map(\.bytes), s.databases.map(\.bytes).sorted(by: >), "biggest first")
        let big = try XCTUnwrap(s.tables.first { $0.table == "fx_big" }, "tables: \(s.tables.map(\.table))")
        XCTAssertGreaterThan(big.totalBytes, 5 << 20)
        XCTAssertEqual(big.totalBytes, s.tables.map(\.totalBytes).max(), "the fixture's big table is the biggest")
        XCTAssertGreaterThanOrEqual(big.totalBytes, big.tableBytes + big.indexBytes - 1)
        let dirty = try XCTUnwrap(s.tables.first { $0.table == "fx_dirty" })
        XCTAssertTrue(StorageRules.needVacuum(s.tables).contains { $0.table == "fx_dirty" }, "dead rows: \(String(describing: dirty.dead)) of \(String(describing: dirty.live))")
        let unused = try XCTUnwrap(s.unusedIndexes.first { $0.index == "fx_big_unused_idx" }, "unused: \(s.unusedIndexes.map(\.index))")
        XCTAssertEqual(unused.scans, 0)
        XCTAssertNil(s.unusedIndexes.first { $0.index == "fx_big_pkey" }, "a primary key is never offered")
        XCTAssertNil(s.unusedIndexes.first { $0.index == "fx_big_used_idx" }, "an index that was scanned is not unused")
    }
}
