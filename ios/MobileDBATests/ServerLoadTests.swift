import XCTest
@testable import MobileDBA

/// F85: server load. The rules (pure), then real servers (TEST_RUNNER_HOLD_LOAD=1 with DIRECT_PG_* and/or DIRECT_ORA_*).
final class ServerLoadTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func pg(_ at: Double, commits: Double = 0, rollbacks: Double = 0, read: Double = 0, hit: Double = 0, written: Double = 0, wal: Double = 0, temp: Double = 0, io: Double = 0,
                    gauges: [String: Double] = [:]) -> LoadReading {
        var r = LoadReading(time: t0.addingTimeInterval(at), kind: .postgres)
        r.counters = ["commits": commits, "rollbacks": rollbacks, "blks_read": read, "blks_hit": hit, "tup_returned": 0, "tup_written": written, "temp_bytes": temp, "wal_bytes": wal, "io_ms": io]
        r.gauges = ["block_size": 8192, "max_connections": 100, "connections": 10, "active": 0, "on_cpu": 0, "wait_io": 0, "wait_lock": 0, "wait_other": 0, "idle_xact": 0, "track_io_timing": 0, "sees_all": 1]
        for (k, v) in gauges { r.gauges[k] = v }
        return r
    }
    private func ora(_ at: Double, counters: [String: Double] = [:], gauges: [String: Double] = [:], cores: Int? = 4) -> LoadReading {
        var r = LoadReading(time: t0.addingTimeInterval(at), kind: .oracle); r.counters = counters; r.gauges = gauges; r.cores = cores; return r
    }
    private func snap(_ r: LoadReading) -> LoadSnapshot { ServerLoad.snapshot(r, previous: nil) }

    // MARK: rates

    func testARateIsTheCounterChangeOverTheTimeBetweenReadings() {
        XCTAssertEqual(ServerLoad.rate("commits", pg(2, commits: 160), pg(0, commits: 100)), 30)
        XCTAssertNil(ServerLoad.rate("commits", pg(2, commits: 50), pg(0, commits: 100)), "a counter that went down (a reset or restart) gives no rate")
        XCTAssertNil(ServerLoad.rate("commits", pg(0.2, commits: 160), pg(0, commits: 100)), "two readings a blink apart prove nothing")
        XCTAssertNil(ServerLoad.rate("commits", pg(2, commits: 160), nil)); XCTAssertNil(ServerLoad.rate("nope", pg(2), pg(0)))
        XCTAssertEqual(ServerLoad.rate("commits", pg(2, commits: 100), pg(0, commits: 100)), 0, "no change is a rate of zero")
    }
    func testThePostgresFirstReadingHasTheSessionsButNoRatesYet() {
        let s = snap(pg(0, gauges: ["active": 3, "on_cpu": 2]))
        XCTAssertTrue(s.measuring); XCTAssertEqual(s.metric("active")?.value, 3); XCTAssertEqual(s.metric("cpuSessions")?.value, 2)
        for id in ["tps", "diskReads", "walBytes", "cacheHit", "rowsWritten"] { XCTAssertNil(s.metric(id), id) }
    }
    func testPostgresRatesFromTwoReadings() {
        let a = pg(0, commits: 1000, rollbacks: 10, read: 100, hit: 900, written: 5000, wal: 1_000_000, temp: 0)
        let b = pg(4, commits: 1400, rollbacks: 20, read: 300, hit: 1700, written: 9000, wal: 5_000_000, temp: 8192 * 4)
        let s = ServerLoad.snapshot(b, previous: a)
        XCTAssertFalse(s.measuring)
        XCTAssertEqual(s.metric("tps")?.value, 102.5, "commits and rollbacks together")
        XCTAssertEqual(s.metric("rollbacks")?.value, 2.5)
        XCTAssertEqual(s.metric("diskReads")?.value, 50 * 8192, "blocks per second times the block size")
        XCTAssertEqual(s.metric("cacheHit")?.value ?? 0, 80, accuracy: 0.001, "800 hits against 200 reads in the interval, not since the server started")
        XCTAssertEqual(s.metric("walBytes")?.value, 1_000_000); XCTAssertEqual(s.metric("rowsWritten")?.value, 1000); XCTAssertEqual(s.metric("tempBytes")?.value, 8192)
        XCTAssertNil(s.metric("ioWait"), "needs track_io_timing"); XCTAssertTrue(s.notes.contains { $0.contains("track_io_timing") })
    }
    func testIOWaitAppearsWithTrackIOTiming() {
        let s = ServerLoad.snapshot(pg(2, io: 600, gauges: ["track_io_timing": 1]), previous: pg(0, io: 0, gauges: ["track_io_timing": 1]))
        XCTAssertEqual(s.metric("ioWait")?.value, 300, "milliseconds of waiting per second"); XCTAssertFalse(s.notes.contains { $0.contains("track_io_timing") })
    }
    func testIdleServerShowsNoCacheHitInsteadOfADivisionByZero() {
        let s = ServerLoad.snapshot(pg(2, commits: 5, read: 0, hit: 0), previous: pg(0, commits: 5))
        XCTAssertNil(s.metric("cacheHit")); XCTAssertEqual(s.metric("tps")?.value, 0)
    }
    func testAUserWhoSeesOnlyItsOwnSessionsIsToldSo() {
        XCTAssertTrue(snap(pg(0, gauges: ["sees_all": 0])).notes.contains { $0.contains("only its own sessions") })
        XCTAssertFalse(snap(pg(0)).notes.contains { $0.contains("only its own sessions") })
    }
    func testConnectionUseIsAPercentOfTheLimitAndNeverOver100() {
        XCTAssertEqual(snap(pg(0, gauges: ["connections": 85, "max_connections": 100])).metric("connUse")?.value, 85)
        XCTAssertEqual(snap(pg(0, gauges: ["connections": 120, "max_connections": 100])).metric("connUse")?.value, 100)
    }

    // MARK: Oracle

    func testOracleRatesFromTwoReadings() {
        let a = ora(0, counters: ["BUSY_TIME": 1000, "IDLE_TIME": 3000, "IOWAIT_TIME": 100, "DB CPU": 5_000_000, "DB time": 10_000_000, "physical read total bytes": 1_000_000,
                                  "physical write total bytes": 0, "physical read total IO requests": 100, "redo size": 0, "user commits": 50, "user rollbacks": 0, "execute count": 1000,
                                  "session logical reads": 10_000, "physical reads": 1000, "seq_waits": 100, "seq_us": 200_000])
        let b = ora(10, counters: ["BUSY_TIME": 2600, "IDLE_TIME": 6400, "IOWAIT_TIME": 300, "DB CPU": 15_000_000, "DB time": 35_000_000, "physical read total bytes": 21_000_000,
                                   "physical write total bytes": 5_000_000, "physical read total IO requests": 400, "redo size": 2_000_000, "user commits": 150, "user rollbacks": 10, "execute count": 3000,
                                   "session logical reads": 30_000, "physical reads": 3000, "seq_waits": 300, "seq_us": 1_000_000], gauges: ["LOAD": 3.5, "active": 2, "on_cpu": 1])
        let s = ServerLoad.snapshot(b, previous: a)
        XCTAssertFalse(s.measuring)
        XCTAssertEqual(s.metric("hostCPU")?.value ?? 0, 1600.0 / 5000.0 * 100, accuracy: 0.001, "busy against busy + idle in the interval")
        XCTAssertEqual(s.metric("cpuIOWait")?.value ?? 0, 200.0 / 5000.0 * 100, accuracy: 0.001)
        XCTAssertEqual(s.metric("dbCPU")?.value, 1.0, "10 s of CPU over 10 s is one core"); XCTAssertEqual(s.metric("aas")?.value, 2.5, "25 s of DB time over 10 s")
        XCTAssertEqual(s.metric("osLoad")?.value, 3.5)
        XCTAssertEqual(s.metric("diskReads")?.text, "1.9 MiB/s"); XCTAssertEqual(s.metric("diskWrites")?.value, 500_000); XCTAssertEqual(s.metric("readIOPS")?.value, 30); XCTAssertEqual(s.metric("redo")?.value, 200_000)
        XCTAssertEqual(s.metric("readLatency")?.value ?? 0, 4.0, accuracy: 0.001, "800 ms over 200 single-block reads"); XCTAssertEqual(s.metric("cacheHit")?.value ?? 0, 90, accuracy: 0.001)
        XCTAssertEqual(s.metric("tps")?.value, 11, "commits and rollbacks"); XCTAssertEqual(s.metric("executions")?.value, 200); XCTAssertEqual(s.metric("logicalReads")?.value, 2000)
        XCTAssertEqual(s.metric("active")?.value, 2); XCTAssertEqual(s.cores, 4)
    }
    func testOracleFirstReadingHasSessionsAndLoadButNoRatesAndAResetGivesNoRate() {
        let first = ServerLoad.snapshot(ora(0, counters: ["BUSY_TIME": 10, "IDLE_TIME": 10], gauges: ["LOAD": 1, "active": 1]), previous: nil)
        XCTAssertTrue(first.measuring); XCTAssertNotNil(first.metric("osLoad")); XCTAssertNil(first.metric("hostCPU")); XCTAssertNil(first.metric("diskReads"))
        let reset = ServerLoad.snapshot(ora(5, counters: ["BUSY_TIME": 1, "IDLE_TIME": 1]), previous: ora(0, counters: ["BUSY_TIME": 10, "IDLE_TIME": 10]))
        XCTAssertNil(reset.metric("hostCPU"), "counters that went down (an instance restart) are not a rate")
        XCTAssertNil(ServerLoad.snapshot(ora(5, counters: ["BUSY_TIME": 5, "IDLE_TIME": 5]), previous: ora(0, counters: ["BUSY_TIME": 5, "IDLE_TIME": 5])).metric("hostCPU"), "a CPU that counted nothing has no share")
    }
    func testUnitsAreWrittenForAHuman() {
        XCTAssertEqual(LoadUnit.percent.format(7.26), "7.3 %"); XCTAssertEqual(LoadUnit.percent.format(93.4), "93 %")
        XCTAssertEqual(LoadUnit.perSecond.format(0), "0.0 /s"); XCTAssertEqual(LoadUnit.perSecond.format(1234), "1.2K /s"); XCTAssertEqual(LoadUnit.perSecond.format(120), "120 /s")
        XCTAssertEqual(LoadUnit.bytesPerSecond.format(-5), "0 B/s", "never negative"); XCTAssertEqual(LoadUnit.milliseconds.format(35), "35 ms")
    }

    // MARK: judging

    /// A snapshot judged on its own: the figures are given as the metrics they would have become.
    private func issues(_ m: [String: Double], cores: Int? = 4) -> [HealthIssue] {
        let ids = ["Host CPU Utilization (%)": ("hostCPU", LoadGroup.cpu, LoadUnit.percent), "Average Active Sessions": ("aas", .sessions, .cores), "Current OS Load": ("osLoad", .cpu, .load),
                   "Average Synchronous Single-Block Read Latency": ("readLatency", .io, .milliseconds)]
        let metrics = m.compactMap { k, v in ids[k].map { LoadMetric(id: $0.0, group: $0.1, title: k, value: v, unit: $0.2) } }
        return ServerLoad.assess(LoadSnapshot(metrics: metrics, cores: cores, notes: [], measuring: false))
    }
    func testHostCPUWarnsFrom85AndIsCriticalFrom95() {
        XCTAssertTrue(issues(["Host CPU Utilization (%)": 84.9]).isEmpty)
        XCTAssertEqual(issues(["Host CPU Utilization (%)": 85]).map(\.severity), [.warning])
        XCTAssertEqual(issues(["Host CPU Utilization (%)": 95]).map(\.severity), [.critical])
    }
    func testActiveSessionsAndLoadAreJudgedPerCoreOnlyWhenTheCoresAreKnown() {
        XCTAssertTrue(issues(["Average Active Sessions": 3.9]).isEmpty)
        XCTAssertEqual(issues(["Average Active Sessions": 4]).map(\.severity), [.warning]); XCTAssertEqual(issues(["Average Active Sessions": 8]).map(\.severity), [.critical])
        XCTAssertEqual(issues(["Current OS Load": 12]).map(\.severity), [.critical])
        XCTAssertTrue(issues(["Average Active Sessions": 50], cores: nil).isEmpty, "no cores, no verdict")
    }
    func testSlowSingleBlockReadsAreFlagged() {
        XCTAssertTrue(issues(["Average Synchronous Single-Block Read Latency": 19]).isEmpty)
        XCTAssertEqual(issues(["Average Synchronous Single-Block Read Latency": 20]).map(\.severity), [.warning]); XCTAssertEqual(issues(["Average Synchronous Single-Block Read Latency": 50]).map(\.severity), [.critical])
    }
    func testPostgresConnectionsSessionsWaitingAndLockWaiters() {
        func pgIssues(_ g: [String: Double]) -> [HealthIssue] { ServerLoad.assess(snap(pg(0, gauges: g))) }
        XCTAssertEqual(pgIssues(["connections": 80]).map(\.severity), [.warning]); XCTAssertEqual(pgIssues(["connections": 95]).map(\.severity), [.critical]); XCTAssertTrue(pgIssues(["connections": 79]).isEmpty)
        XCTAssertEqual(pgIssues(["active": 6, "on_cpu": 2, "wait_io": 4]).count, 1, "four of six active sessions are waiting")
        XCTAssertTrue(pgIssues(["active": 3, "on_cpu": 0, "wait_io": 3]).isEmpty, "too few sessions to say")
        XCTAssertTrue(pgIssues(["active": 6, "on_cpu": 5, "wait_io": 1]).isEmpty)
        XCTAssertTrue(pgIssues(["active": 3, "on_cpu": 0, "wait_lock": 3]).contains { $0.text.contains("locks") })
    }
    func testAHealthyServerHasNothingToReportAndTheWorstComesFirst() {
        XCTAssertTrue(issues(["Host CPU Utilization (%)": 12, "Average Active Sessions": 0.4, "Current OS Load": 0.5, "Average Synchronous Single-Block Read Latency": 2]).isEmpty)
        let mixed = issues(["Host CPU Utilization (%)": 99, "Average Synchronous Single-Block Read Latency": 25])
        XCTAssertEqual(mixed.map(\.severity), [.critical, .warning])
    }
    func testASlowCacheMattersOnlyWhileTheDiskIsBusy() {
        let busy = ServerLoad.snapshot(pg(2, read: 2000, hit: 2000), previous: pg(0))           // 1000 blocks/s read, 50 % hit
        XCTAssertTrue(ServerLoad.assess(busy).contains { $0.text.contains("cache") })
        let quiet = ServerLoad.snapshot(pg(2, read: 20, hit: 20), previous: pg(0))               // 50 % hit but 10 blocks/s
        XCTAssertTrue(ServerLoad.assess(quiet).isEmpty)
    }

    // MARK: the tool and the queries

    func testTheToolIsForBothEnginesInTheMonitorGroup() {
        XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.load)); XCTAssertTrue(DatabaseTool.available(for: .postgres).contains(.load)); XCTAssertEqual(DatabaseTool.load.group, .monitor)
    }
    func testTheQueriesOnlyRead() {
        for q in [PostgresDirect.loadSQL, OracleDirect.loadSysstatSQL, OracleDirect.loadOsstatSQL, OracleDirect.loadTimeModelSQL, OracleDirect.loadReadEventSQL, OracleDirect.loadSessionsSQL].map({ $0.lowercased() }) {
            for bad in ["insert ", "update ", "delete ", "drop ", "alter ", "create ", "truncate "] { XCTAssertFalse(q.contains(bad), bad) }
        }
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment

    func testRealPostgresRatesFollowARealWorkload() async throws {
        guard env["HOLD_LOAD"] != nil, let host = env["DIRECT_PG_HOST"] else { throw XCTSkip("HOLD_LOAD / DIRECT_PG_* not set") }
        var db = DirectDatabase(); db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!; db.username = env["DIRECT_PG_USER"]!; db.name = "pg"
        let pw = env["DIRECT_PG_PASSWORD"]!
        let table = "mdba_load_" + String(UUID().uuidString.prefix(8)).lowercased().replacingOccurrences(of: "-", with: "")
        try await PostgresDirect.withConnection(db, password: pw) { c in _ = try await PostgresDirect.rows(c, "CREATE TABLE \(table) (n int, pad text)") }
        // one session writes in many small transactions, another burns CPU
        let writer = Task { try await PostgresDirect.withConnection(db, password: pw) { c in
            for _ in 0 ..< 10_000_000 { try Task.checkCancellation(); _ = try await PostgresDirect.rows(c, "INSERT INTO \(table) SELECT g, md5(g::text) FROM generate_series(1, 500) g") }
        } }
        let burner = Task { try await PostgresDirect.withConnection(db, password: pw) { c in _ = try await PostgresDirect.rows(c, "SET statement_timeout = '25s'"); _ = try? await PostgresDirect.rows(c, "SELECT count(*) FROM generate_series(1, 400000000) g WHERE g % 7 = 0") } }
        defer { writer.cancel(); burner.cancel() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let first = try await PostgresDirect.loadReading(db, password: pw)
        XCTAssertTrue(ServerLoad.snapshot(first, previous: nil).measuring)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let second = try await PostgresDirect.loadReading(db, password: pw)
        let s = ServerLoad.snapshot(second, previous: first)
        XCTAssertFalse(s.measuring)
        XCTAssertGreaterThan(s.metric("tps")?.value ?? 0, 5, "the writer commits all the time: \(s.metrics)")
        XCTAssertGreaterThan(s.metric("rowsWritten")?.value ?? 0, 1000); XCTAssertGreaterThan(s.metric("walBytes")?.value ?? 0, 10_000)
        XCTAssertGreaterThanOrEqual(s.metric("cpuSessions")?.value ?? 0, 1, "the CPU burner is an active session with no wait: \(s.metrics)")
        XCTAssertGreaterThanOrEqual(s.metric("active")?.value ?? 0, 1)
        XCTAssertNotNil(s.metric("connUse")); XCTAssertNotNil(s.metric("cacheHit"))
        for m in s.metrics { XCTAssertTrue(m.value.isFinite && m.value >= 0, "\(m.id) = \(m.value)") }
        writer.cancel(); burner.cancel()
        _ = await writer.result; _ = await burner.result
        try await PostgresDirect.withConnection(db, password: pw) { c in _ = try await PostgresDirect.rows(c, "DROP TABLE \(table)") }
    }

    func testRealOracleShowsCPUAndSessionsWhileAQueryBurnsCPU() async throws {
        guard env["HOLD_LOAD"] != nil, let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("HOLD_LOAD / DIRECT_ORA_* not set") }
        var db = DirectDatabase(); db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!; db.name = "ora"
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let burner = Task { try await OracleDirect.withConnection(db, password: pw) { c in
            _ = try await OracleDirect.rows(c, "DECLARE x NUMBER := 0; BEGIN FOR i IN 1 .. 300000000 LOOP x := x + SQRT(i); END LOOP; END;")
        } }
        defer { burner.cancel() }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let first = try await OracleDirect.loadReading(db, password: pw)
        XCTAssertTrue(ServerLoad.snapshot(first, previous: nil).measuring)
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let second = try await OracleDirect.loadReading(db, password: pw)
        let s = ServerLoad.snapshot(second, previous: first)
        XCTAssertFalse(s.measuring)
        XCTAssertGreaterThanOrEqual(s.metric("active")?.value ?? 0, 1, "the burner is an active session: \(s.metrics)")
        XCTAssertGreaterThanOrEqual(s.metric("cpuSessions")?.value ?? 0, 1, "and it is on CPU (state is not WAITING)")
        XCTAssertGreaterThan(s.metric("hostCPU")?.value ?? 0, 5, "one busy session raises the host CPU: \(s.metrics) \(s.notes)")
        XCTAssertGreaterThan(s.metric("dbCPU")?.value ?? 0, 0.3, "the database used CPU: \(s.metrics)"); XCTAssertGreaterThan(s.metric("aas")?.value ?? 0, 0.3)
        XCTAssertNotNil(s.metric("osLoad")); XCTAssertGreaterThan(s.cores ?? 0, 0, "from v$osstat")
        for id in ["diskReads", "diskWrites", "redo", "tps", "executions", "logicalReads"] { XCTAssertNotNil(s.metric(id), id) }
        for m in s.metrics { XCTAssertTrue(m.value.isFinite && m.value >= 0, "\(m.id) = \(m.value)") }
    }
}
