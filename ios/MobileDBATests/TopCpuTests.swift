import XCTest
@testable import MobileDBA

/// F87: top SQL by CPU. The rules (pure), then real servers (TEST_RUNNER_HOLD_CPU=1 with DIRECT_PG_* and/or DIRECT_ORA_*).
final class TopCpuTests: XCTestCase {
    private func st(_ id: String, cpu: Double, share: Double, calls: Int64 = 10, elapsed: Double? = nil, user: String? = "app") -> CpuStatement {
        CpuStatement(id: id, user: user, database: nil, query: "SELECT \(id) FROM t", calls: calls, cpuMs: cpu, elapsedMs: elapsed ?? cpu, logicalReads: nil, shareOfCpu: share)
    }
    private func result(_ s: [CpuStatement], ioTimingOff: Bool = false, estimated: Bool = false) -> TopCpu {
        TopCpu(source: "x", available: true, reason: nil, estimated: estimated, ioTimingOff: ioTimingOff, statsSinceSeconds: nil, totalCpuMs: s.reduce(0) { $0 + $1.cpuMs }, statements: s)
    }

    func testRankedBiggestCpuFirstWithStableTies() {
        let r = TopCpuRules.ranked([st("b", cpu: 5, share: 5), st("a", cpu: 5, share: 5), st("c", cpu: 50, share: 50)])
        XCTAssertEqual(r.map(\.id), ["c", "a", "b"])
    }

    func testPerCallAndCpuOfElapsed() {
        let s = st("a", cpu: 1000, share: 10, calls: 4, elapsed: 8000)
        XCTAssertEqual(s.cpuPerCallMs, 250, accuracy: 0.001); XCTAssertEqual(s.cpuOfElapsed, 12.5, accuracy: 0.001)
        XCTAssertEqual(st("z", cpu: 5, share: 1, calls: 0).cpuPerCallMs, 0, "no division by zero")
        XCTAssertEqual(st("y", cpu: 5, share: 1, elapsed: 0).cpuOfElapsed, 0)
        XCTAssertEqual(st("x", cpu: 9, share: 1, elapsed: 3).cpuOfElapsed, 100, "capped: CPU cannot exceed the elapsed time")
    }

    func testADominantStatementIsReported() {
        let issues = TopCpuRules.assess(result([st("a", cpu: 900, share: 90), st("b", cpu: 100, share: 10)]))
        XCTAssertEqual(issues.count, 1); XCTAssertEqual(issues[0].severity, .critical); XCTAssertTrue(issues[0].text.contains("90%"), issues[0].text)
    }

    func testAModerateShareIsAWarningAndASmallOneIsNothing() {
        XCTAssertEqual(TopCpuRules.assess(result([st("a", cpu: 40, share: 40), st("b", cpu: 60, share: 20)])).map(\.severity), [.warning])
        XCTAssertTrue(TopCpuRules.assess(result([st("a", cpu: 10, share: 10), st("b", cpu: 10, share: 10)])).isEmpty)
    }

    func testIOTimingOffIsExplained() {
        let issues = TopCpuRules.assess(result([st("a", cpu: 1, share: 5)], ioTimingOff: true, estimated: true))
        XCTAssertEqual(issues.count, 1); XCTAssertTrue(issues[0].text.contains("track_io_timing"))
    }

    func testAnUnavailableResultHasNoFindings() {
        XCTAssertTrue(TopCpuRules.assess(.unavailable("x", "not installed")).isEmpty)
    }

    func testOnCpuNowKeepsOnlyMostlyRunningSessions() {
        func p(_ id: String, _ events: [(String, Int)]) -> SessionWaitProfile {
            SessionWaitProfile(id: id, user: nil, database: nil, program: nil, sql: "q", activeSamples: events.reduce(0) { $0 + $1.1 }, totalSamples: 5,
                               events: events.map { SessionWaitCount(waitType: $0.0, waitEvent: $0.0, samples: $0.1) }, blockedBy: [])
        }
        let r = TopCpuRules.onCpuNow([p("1", [("CPU", 5)]), p("2", [("Lock", 4), ("CPU", 1)]), p("3", [("CPU", 3), ("IO", 2)]), p("4", [])])
        XCTAssertEqual(r.map(\.id), ["1", "3"])
    }

    func testToolIsOfferedForBothEngines() {
        XCTAssertTrue(DatabaseTool.available(for: .postgres).contains(.topCpu)); XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.topCpu))
        XCTAssertEqual(DatabaseTool.topCpu.group, .performance)
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment

    func testRealPostgresRanksTheCpuBurnerFirst() async throws {
        guard env["HOLD_CPU"] != nil, let host = env["DIRECT_PG_HOST"] else { throw XCTSkip("HOLD_CPU / DIRECT_PG_* not set") }
        var db = DirectDatabase(); db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!; db.username = env["DIRECT_PG_USER"]!; db.name = "pg"
        let pw = env["DIRECT_PG_PASSWORD"]!
        try await PostgresDirect.withConnection(db, password: pw) { c in
            _ = try await PostgresDirect.rows(c, "SELECT pg_stat_statements_reset()")
            for _ in 0 ..< 3 { _ = try await PostgresDirect.rows(c, "SELECT count(*) AS burn FROM generate_series(1, 6000000) g WHERE g % 7 = 0") }
            for _ in 0 ..< 200 { _ = try await PostgresDirect.rows(c, "SELECT 1 AS tiny") }
        }
        let r = try await PostgresDirect.topCpu(db, password: pw, limit: 10)
        XCTAssertTrue(r.available, r.reason ?? ""); XCTAssertTrue(r.estimated)
        XCTAssertTrue(r.statements.first?.query.contains("generate_series") ?? false, "the burner is first: \(r.statements.map(\.query))")
        XCTAssertGreaterThan(r.statements.first?.shareOfCpu ?? 0, 50)
        XCTAssertEqual(r.statements.first?.calls, 3)
        XCTAssertGreaterThan(r.totalCpuMs, 100)
        for s in r.statements { XCTAssertTrue(s.cpuMs >= 0 && s.shareOfCpu >= 0 && s.shareOfCpu <= 100.001, "\(s)") }
        XCTAssertEqual(r.statements.map(\.cpuMs), r.statements.map(\.cpuMs).sorted(by: >))
    }

    func testRealOracleRanksTheCpuBurnerFirst() async throws {
        guard env["HOLD_CPU"] != nil, let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("HOLD_CPU / DIRECT_ORA_* not set") }
        var db = DirectDatabase(); db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!; db.name = "ora"
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let tag = "mdba" + String(UUID().uuidString.prefix(6)).lowercased()
        // statements parsed by SYSTEM and the other built-in schemas are left out on purpose, so the burner runs as an ordinary user
        let appUser = "MDBA_CPU_" + String(UUID().uuidString.prefix(6)).uppercased(), appPw = "Cpu_" + String(UUID().uuidString.prefix(10))
        try await OracleDirect.withConnection(db, password: pw) { c in
            _ = try await OracleDirect.rows(c, "CREATE USER \(appUser) IDENTIFIED BY \"\(appPw)\""); _ = try await OracleDirect.rows(c, "GRANT CREATE SESSION TO \(appUser)")
        }
        var appDb = db; appDb.username = appUser
        try await OracleDirect.withConnection(appDb, password: appPw) { c in
            _ = try await OracleDirect.rows(c, "SELECT /* \(tag) */ COUNT(*) AS BURN FROM (SELECT LEVEL l FROM dual CONNECT BY LEVEL <= 2000) a, (SELECT LEVEL l FROM dual CONNECT BY LEVEL <= 1500) b WHERE MOD(a.l * b.l, 7) = 0")
            for _ in 0 ..< 50 { _ = try await OracleDirect.rows(c, "SELECT /* \(tag)tiny */ 1 AS ONE FROM dual") }
        }
        let r = try await OracleDirect.topCpu(db, password: pw, limit: 25)
        try await OracleDirect.withConnection(db, password: pw) { c in _ = try await OracleDirect.rows(c, "DROP USER \(appUser) CASCADE") }
        XCTAssertTrue(r.available, r.reason ?? ""); XCTAssertFalse(r.estimated)
        let mine = r.statements.first { $0.query.contains(tag) && !$0.query.contains("tiny") }
        XCTAssertNotNil(mine, "the burner is listed: \(r.statements.map { $0.query.prefix(60) })")
        XCTAssertGreaterThan(mine?.cpuMs ?? 0, 50)
        XCTAssertEqual(mine?.user, appUser)
        XCTAssertEqual(r.statements.first?.id, mine?.id, "the burner uses the most CPU")
        XCTAssertEqual(r.statements.map(\.cpuMs), r.statements.map(\.cpuMs).sorted(by: >))
        for s in r.statements { XCTAssertTrue(s.shareOfCpu >= 0 && s.shareOfCpu <= 100.001, "\(s)") }
    }
}
