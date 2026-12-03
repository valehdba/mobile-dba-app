import XCTest
import PostgresNIO
@testable import MobileDBA

/// F52: the rules (pure) and the real counters (TEST_RUNNER_HOLD_DBSTATS=1, DBSTATS_PORT; trust authentication).
final class DatabaseStatsTests: XCTestCase {
    private func stat(_ name: String = "shop", commits: Int64 = 100_000, rollbacks: Int64 = 100, hit: Int64 = 990_000, read: Int64 = 10_000, tempBytes: Int64 = 0, deadlocks: Int64 = 0,
                      csum: Int64? = 0, xid: Int64? = 1000, backends: Int = 5, limit: Int = -1) -> PGDatabaseStat {
        PGDatabaseStat(name: name, sizeBytes: 1 << 30, backends: backends, connectionLimit: limit, commits: commits, rollbacks: rollbacks, blocksHit: hit, blocksRead: read, tempFiles: 3,
                       tempBytes: tempBytes, deadlocks: deadlocks, checksumFailures: csum, xidAge: xid, statsReset: nil)
    }
    private func f(_ d: PGDatabaseStat, _ l: AlertLimits = .standard) -> [HealthIssue] { DatabaseStatRules.findings([d], limits: l) }

    func testAHealthyDatabaseHasNothingToSay() { XCTAssertTrue(f(stat()).isEmpty) }
    func testRatios() {
        XCTAssertEqual(stat(commits: 75, rollbacks: 25).rollbackRatio, 0.25); XCTAssertNil(stat(commits: 0, rollbacks: 0).rollbackRatio)
        XCTAssertEqual(stat(hit: 90, read: 10).cacheHitRatio, 0.9); XCTAssertNil(stat(hit: 0, read: 0).cacheHitRatio)
    }
    func testChecksumFailuresAreCriticalAndNilMeansOff() {
        XCTAssertEqual(f(stat(csum: 2)).first?.severity, .critical); XCTAssertTrue(f(stat(csum: 2))[0].text.contains("2 data page checksum failures"))
        XCTAssertTrue(f(stat(csum: nil)).isEmpty)
    }
    func testDeadlocks() {
        XCTAssertEqual(f(stat(deadlocks: 1)).first?.severity, .warning); XCTAssertTrue(f(stat(deadlocks: 1))[0].text.contains("1 deadlock since"))
        XCTAssertEqual(f(stat(deadlocks: 25)).first?.severity, .critical)
    }
    func testRollbacksNeedVolumeAndShare() {
        XCTAssertEqual(f(stat(commits: 60_000, rollbacks: 40_000)).first?.severity, .warning)
        XCTAssertTrue(f(stat(commits: 5, rollbacks: 5)).isEmpty, "ten transactions say nothing")
        XCTAssertTrue(f(stat(commits: 90_000, rollbacks: 10_000)).isEmpty, "ten percent is usual")
    }
    func testCacheHitNeedsVolumeAndIsGradedBySeverity() {
        XCTAssertEqual(f(stat(hit: 850_000, read: 150_000)).first?.severity, .warning)
        XCTAssertEqual(f(stat(hit: 700_000, read: 300_000)).first?.severity, .critical)
        XCTAssertTrue(f(stat(hit: 50, read: 50)).isEmpty, "a few reads say nothing")
    }
    func testTempSpillsXidAgeAndConnectionLimit() {
        XCTAssertTrue(f(stat(tempBytes: 2 << 30))[0].text.contains("work_mem")); XCTAssertTrue(f(stat(tempBytes: 100 << 20)).isEmpty)
        XCTAssertEqual(f(stat(xid: 1_100_000_000)).first?.severity, .warning); XCTAssertEqual(f(stat(xid: 1_600_000_000)).first?.severity, .critical)
        XCTAssertEqual(f(stat(backends: 9, limit: 10)).first?.severity, .warning); XCTAssertEqual(f(stat(backends: 10, limit: 10)).first?.severity, .critical)
        XCTAssertTrue(f(stat(backends: 100, limit: -1)).isEmpty)
    }
    func testWorstFirstAcrossDatabases() {
        let r = DatabaseStatRules.findings([stat("a", deadlocks: 1), stat("b", csum: 1)])
        XCTAssertEqual(r.map(\.severity), [.critical, .warning])
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database(_ name: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_DBSTATS"] != nil, let port = env["DBSTATS_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_DBSTATS / DBSTATS_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = name; d.username = "postgres"; d.name = "dbstats"
        return d
    }
    private func exec(_ d: DirectDatabase, _ sql: String) async throws { try await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private func stats(_ name: String) async throws -> PGDatabaseStat? { try await DirectBackend(db: try database(), password: "x").databaseStats().first { $0.name == name } }

    override func tearDown() async throws {
        guard env["HOLD_DBSTATS"] != nil, let admin = try? database() else { return }
        try? await exec(admin, "DROP DATABASE IF EXISTS ds_test WITH (FORCE)")
    }

    func testRealCountersShowRollbacksTempFilesAndADeadlock() async throws {
        let admin = try database()
        try await exec(admin, "DROP DATABASE IF EXISTS ds_test WITH (FORCE)"); try await exec(admin, "CREATE DATABASE ds_test")
        let ds = try database("ds_test")
        try await exec(ds, "CREATE TABLE ta (id int PRIMARY KEY, v int)"); try await exec(ds, "CREATE TABLE tb (id int PRIMARY KEY, v int)")
        try await exec(ds, "INSERT INTO ta VALUES (1, 0)"); try await exec(ds, "INSERT INTO tb VALUES (1, 0)")
        let before = try await stats("ds_test")

        try await PostgresDirect.withConnection(ds, password: "x") { c in
            for _ in 0 ..< 30 { _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "SELECT 1"); _ = try await PostgresDirect.rows(c, "ROLLBACK") }
            _ = try await PostgresDirect.rows(c, "SET work_mem = '64kB'")
            _ = try await PostgresDirect.rows(c, "SELECT count(*) FROM (SELECT md5(g::text) m FROM generate_series(1, 300000) g ORDER BY 1) s")
        }
        // a deadlock: each session holds one row and wants the other's
        async let one: Void = {
            try? await PostgresDirect.withConnection(ds, password: "x") { c in
                _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "UPDATE ta SET v = 1 WHERE id = 1")
                try await Task.sleep(nanoseconds: 700_000_000); _ = try await PostgresDirect.rows(c, "UPDATE tb SET v = 1 WHERE id = 1"); _ = try await PostgresDirect.rows(c, "COMMIT")
            }
        }()
        async let two: Void = {
            try? await PostgresDirect.withConnection(ds, password: "x") { c in
                _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "UPDATE tb SET v = 2 WHERE id = 1")
                try await Task.sleep(nanoseconds: 700_000_000); _ = try await PostgresDirect.rows(c, "UPDATE ta SET v = 2 WHERE id = 1"); _ = try await PostgresDirect.rows(c, "COMMIT")
            }
        }()
        _ = await (one, two)

        var after: PGDatabaseStat?
        for _ in 0 ..< 30 {
            after = try await stats("ds_test")
            if (after?.deadlocks ?? 0) >= 1, (after?.tempFiles ?? 0) > (before?.tempFiles ?? 0), (after?.rollbacks ?? 0) >= (before?.rollbacks ?? 0) + 30 { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let a = try XCTUnwrap(after)
        XCTAssertGreaterThanOrEqual(a.rollbacks, (before?.rollbacks ?? 0) + 30)
        XCTAssertGreaterThan(a.tempFiles, before?.tempFiles ?? 0); XCTAssertGreaterThan(a.tempBytes, before?.tempBytes ?? 0)
        XCTAssertGreaterThanOrEqual(a.deadlocks, 1, "the deadlock was counted")
        XCTAssertNotNil(a.sizeBytes); XCTAssertNotNil(a.xidAge)
        XCTAssertTrue(DatabaseStatRules.findings([a]).contains { $0.text.contains("deadlock") })
        let all = try await DirectBackend(db: admin, password: "x").databaseStats()
        XCTAssertFalse(all.contains { $0.name.hasPrefix("template") }, "templates are not listed")
        XCTAssertTrue(all.contains { $0.name == "postgres" })
    }
}
