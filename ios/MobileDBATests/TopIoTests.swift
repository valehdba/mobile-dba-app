import XCTest
@testable import MobileDBA

/// F88: top SQL by I/O. The rules (pure), then real servers (TEST_RUNNER_HOLD_IO=1 with DIRECT_PG_* and/or DIRECT_ORA_*).
final class TopIoTests: XCTestCase {
    private let gib: Int64 = 1_073_741_824
    private func st(_ id: String, read: Int64 = 0, write: Int64 = 0, temp: Int64 = 0, share: Double, calls: Int64 = 10, hit: Double? = nil, io: Double? = nil, elapsed: Double = 1000) -> IoStatement {
        IoStatement(id: id, user: "app", database: nil, query: "SELECT \(id) FROM t", calls: calls, readBytes: read, writeBytes: write, tempBytes: temp, ioTimeMs: io, elapsedMs: elapsed, cacheHitPct: hit, shareOfIo: share)
    }
    private func result(_ s: [IoStatement], ioTimingOff: Bool = false) -> TopIo {
        TopIo(source: "x", available: true, reason: nil, ioTimingOff: ioTimingOff, statsSinceSeconds: nil, totalBytes: s.reduce(0) { $0 + $1.totalBytes }, statements: s)
    }

    func testTotalsAndPerCall() {
        let s = st("a", read: 600, write: 300, temp: 100, share: 10, calls: 10)
        XCTAssertEqual(s.totalBytes, 1000); XCTAssertEqual(s.bytesPerCall, 100)
        XCTAssertEqual(st("z", read: 5, share: 1, calls: 0).bytesPerCall, 0, "no division by zero")
    }

    func testIOOfElapsedNeedsAMeasurementAndIsCapped() {
        XCTAssertNil(st("a", read: 1, share: 1, io: nil).ioOfElapsed)
        XCTAssertEqual(st("a", read: 1, share: 1, io: 250, elapsed: 1000).ioOfElapsed ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(st("a", read: 1, share: 1, io: 5000, elapsed: 1000).ioOfElapsed, 100)
        XCTAssertEqual(st("a", read: 1, share: 1, io: 5, elapsed: 0).ioOfElapsed, 0)
    }

    func testRankedByBytesWithStableTies() {
        let r = TopIoRules.ranked([st("b", read: 5, share: 1), st("a", read: 5, share: 1), st("c", read: 5, write: 50, share: 1)])
        XCTAssertEqual(r.map(\.id), ["c", "a", "b"])
    }

    func testADominantStatementIsReported() {
        let i = TopIoRules.assess(result([st("a", read: 9 * gib, share: 90), st("b", read: gib, share: 10)]))
        XCTAssertEqual(i.first?.severity, .critical); XCTAssertTrue(i.first?.text.contains("90%") ?? false, "\(i)")
        XCTAssertEqual(TopIoRules.assess(result([st("a", read: 4 * gib, share: 40), st("b", read: 6 * gib, share: 20)])).map(\.severity), [.warning])
        XCTAssertTrue(TopIoRules.assess(result([st("a", read: 10, share: 10), st("b", read: 10, share: 10)])).isEmpty)
    }

    func testALowCacheHitOnlyCountsForABigRead() {
        XCTAssertEqual(TopIoRules.assess(result([st("a", read: 2 * gib, share: 10, hit: 50)])).count, 1)
        XCTAssertTrue(TopIoRules.assess(result([st("a", read: 10_000_000, share: 10, hit: 50)])).isEmpty, "a small read is not worth a warning")
        XCTAssertTrue(TopIoRules.assess(result([st("a", read: 2 * gib, share: 10, hit: 99)])).isEmpty)
    }

    func testABigSpillIsReported() {
        let i = TopIoRules.assess(result([st("a", temp: 3 * gib, share: 10)]))
        XCTAssertEqual(i.count, 1); XCTAssertTrue(i[0].text.contains("temporary files"))
    }

    func testIOTimingOffIsExplainedAndUnavailableHasNoFindings() {
        XCTAssertTrue(TopIoRules.assess(result([st("a", read: 1, share: 5)], ioTimingOff: true)).first?.text.contains("track_io_timing") ?? false)
        XCTAssertTrue(TopIoRules.assess(.unavailable("x", "no")).isEmpty)
    }

    func testOnIoNowKeepsSessionsMostlyWaitingOnTheDisk() {
        func p(_ id: String, _ e: [(String, Int)]) -> SessionWaitProfile {
            SessionWaitProfile(id: id, user: nil, database: nil, program: nil, sql: "q", activeSamples: e.reduce(0) { $0 + $1.1 }, totalSamples: 5,
                               events: e.map { SessionWaitCount(waitType: $0.0, waitEvent: $0.0, samples: $0.1) }, blockedBy: [])
        }
        let r = TopIoRules.onIoNow([p("1", [("IO", 5)]), p("2", [("User I/O", 4), ("CPU", 1)]), p("3", [("CPU", 4), ("IO", 1)]), p("4", [])])
        XCTAssertEqual(r.map(\.id), ["1", "2"], "PostgreSQL IO and Oracle User I/O both count")
    }

    func testToolIsOfferedForBothEngines() {
        XCTAssertTrue(DatabaseTool.available(for: .postgres).contains(.topIo)); XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.topIo))
        XCTAssertEqual(DatabaseTool.topIo.group, .performance)
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment

    func testRealPostgresRanksTheBigScanAndTheSpillFirst() async throws {
        guard env["HOLD_IO"] != nil, let host = env["DIRECT_PG_HOST"] else { throw XCTSkip("HOLD_IO / DIRECT_PG_* not set") }
        var db = DirectDatabase(); db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!; db.username = env["DIRECT_PG_USER"]!; db.name = "pg"
        let pw = env["DIRECT_PG_PASSWORD"]!
        let table = "mdba_io_" + String(UUID().uuidString.prefix(8)).lowercased().replacingOccurrences(of: "-", with: "")
        try await PostgresDirect.withConnection(db, password: pw) { c in
            _ = try await PostgresDirect.rows(c, "CREATE TABLE \(table) AS SELECT g AS n, md5(g::text) || md5((g + 1)::text) AS pad FROM generate_series(1, 1500000) g")
            _ = try await PostgresDirect.rows(c, "SELECT pg_stat_statements_reset()")
            for _ in 0 ..< 2 { _ = try await PostgresDirect.rows(c, "SELECT count(*) AS scan FROM \(table) WHERE pad > 'zzz'") }
            _ = try await PostgresDirect.rows(c, "SET work_mem = '64kB'")
            _ = try await PostgresDirect.rows(c, "SELECT sum(r) AS sorted FROM (SELECT row_number() OVER (ORDER BY pad) AS r FROM \(table)) x")
            for _ in 0 ..< 100 { _ = try await PostgresDirect.rows(c, "SELECT 1 AS tiny") }
        }
        let r = try await PostgresDirect.topIo(db, password: pw, limit: 10)
        try await PostgresDirect.withConnection(db, password: pw) { c in _ = try await PostgresDirect.rows(c, "DROP TABLE \(table)") }
        XCTAssertTrue(r.available, r.reason ?? "")
        let scan = r.statements.first { $0.query.contains("WHERE pad >") }, sort = r.statements.first { $0.query.contains("ORDER BY pad") }
        XCTAssertNotNil(scan, "\(r.statements.map { $0.query.prefix(50) })"); XCTAssertNotNil(sort)
        XCTAssertEqual(scan?.calls, 2); XCTAssertGreaterThan(scan?.readBytes ?? 0, 50_000_000, "the table is read from outside shared_buffers")
        XCTAssertGreaterThan(sort?.tempBytes ?? 0, 10_000_000, "a 64 kB work_mem forces the sort to spill")
        XCTAssertEqual(r.statements.map(\.totalBytes), r.statements.map(\.totalBytes).sorted(by: >))
        XCTAssertEqual(r.statements.reduce(0.0) { $0 + $1.shareOfIo }, 100, accuracy: 0.5, "the shares of every returned statement add up (fewer than the limit exist)")
        XCTAssertFalse(r.statements.contains { $0.query.contains("tiny") }, "statements without I/O are left out")
    }

    func testRealOracleRanksTheBigScanFirst() async throws {
        guard env["HOLD_IO"] != nil, let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("HOLD_IO / DIRECT_ORA_* not set") }
        var db = DirectDatabase(); db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!; db.name = "ora"
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let tag = "mdba" + String(UUID().uuidString.prefix(6)).lowercased()
        let appUser = "MDBA_IO_" + String(UUID().uuidString.prefix(6)).uppercased(), appPw = "Io_" + String(UUID().uuidString.prefix(10))
        try await OracleDirect.withConnection(db, password: pw) { c in
            _ = try await OracleDirect.rows(c, "CREATE USER \(appUser) IDENTIFIED BY \"\(appPw)\" QUOTA UNLIMITED ON USERS")
            _ = try await OracleDirect.rows(c, "GRANT CREATE SESSION, CREATE TABLE TO \(appUser)")
        }
        var appDb = db; appDb.username = appUser
        try await OracleDirect.withConnection(appDb, password: appPw) { c in
            _ = try await OracleDirect.rows(c, "CREATE TABLE /* \(tag)ctas */ big AS SELECT LEVEL AS n, RPAD('x', 300, 'x') AS pad FROM dual CONNECT BY LEVEL <= 400000")
            for _ in 0 ..< 2 { _ = try await OracleDirect.rows(c, "SELECT /* \(tag) */ COUNT(*) AS C FROM big WHERE pad LIKE '%y'") }
            _ = try await OracleDirect.rows(c, "BEGIN FOR r IN (SELECT /* \(tag)blk */ COUNT(*) AS c FROM big WHERE pad LIKE '%z') LOOP NULL; END LOOP; END;")
        }
        let r = try await OracleDirect.topIo(db, password: pw, limit: 25)
        try await OracleDirect.withConnection(db, password: pw) { c in _ = try await OracleDirect.rows(c, "DROP USER \(appUser) CASCADE") }
        XCTAssertTrue(r.available, r.reason ?? "")
        let mine = r.statements.filter { $0.query.contains(tag) }
        XCTAssertFalse(mine.isEmpty, "\(r.statements.map { $0.query.prefix(60) })")
        XCTAssertGreaterThan(mine.map(\.totalBytes).max() ?? 0, 10_000_000, "the table creation or the scan moves tens of megabytes")
        XCTAssertEqual(mine.first?.user, appUser)
        XCTAssertFalse(r.statements.contains { $0.query.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("BEGIN") }, "a PL/SQL block repeats the I/O of the statements inside it")
        XCTAssertTrue(r.statements.contains { $0.query.uppercased().contains("LIKE '%Z'") }, "the statement inside the block is listed (Oracle rewrites it without the comment)")
        XCTAssertEqual(r.statements.map(\.totalBytes), r.statements.map(\.totalBytes).sorted(by: >))
        for s in r.statements { XCTAssertTrue(s.shareOfIo >= 0 && s.shareOfIo <= 100.001, "\(s)") }
    }
}
