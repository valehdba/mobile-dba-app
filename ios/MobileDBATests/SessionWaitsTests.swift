import XCTest
@testable import MobileDBA

/// F86: wait events by session. The counting and the rules (pure), then real servers (TEST_RUNNER_HOLD_WAITS=1 with DIRECT_PG_* and/or DIRECT_ORA_*).
final class SessionWaitsTests: XCTestCase {
    private func s(_ id: String, _ type: String, _ event: String, user: String? = "app", blockedBy: String? = nil, sql: String? = nil) -> SessionWaitSample {
        SessionWaitSample(sessionID: id, user: user, database: nil, program: nil, sql: sql, waitType: type, waitEvent: event, blockedBy: blockedBy)
    }

    func testCountsEachSessionSeparately() {
        let taken = [[s("1", "Lock", "transactionid"), s("2", "CPU", "CPU")],
                     [s("1", "Lock", "transactionid"), s("2", "IO", "DataFileRead")],
                     [s("1", "Lock", "transactionid")]]
        let p = SessionWaits.profiles(taken)
        XCTAssertEqual(p.map(\.id), ["1", "2"], "the session active in most snapshots comes first")
        XCTAssertEqual(p[0].activeSamples, 3); XCTAssertEqual(p[0].dominant?.waitEvent, "transactionid"); XCTAssertEqual(p[0].activeShare, 1, accuracy: 0.001)
        XCTAssertEqual(p[1].activeSamples, 2); XCTAssertEqual(p[1].totalSamples, 3)
        XCTAssertEqual(p[1].events.map(\.waitEvent).sorted(), ["CPU", "DataFileRead"])
    }

    func testEventsAreSortedAndTiesAreStable() {
        let taken = [[s("1", "IO", "b")], [s("1", "IO", "a")], [s("1", "CPU", "CPU")], [s("1", "CPU", "CPU")]]
        let e = SessionWaits.profiles(taken)[0].events
        XCTAssertEqual(e.first?.waitEvent, "CPU"); XCTAssertEqual(e.first?.samples, 2)
        XCTAssertEqual(e.map(\.waitEvent), SessionWaits.profiles(taken)[0].events.map(\.waitEvent), "same input, same order")
    }

    func testBlockersAreCollectedOnce() {
        let taken = [[s("5", "Lock", "tuple", blockedBy: "9")], [s("5", "Lock", "tuple", blockedBy: "9,11")], [s("5", "Lock", "tuple", blockedBy: "")]]
        XCTAssertEqual(SessionWaits.profiles(taken)[0].blockedBy, ["11", "9"])
    }

    func testTheLatestSampleDecidesTheUserAndSql() {
        let taken = [[s("1", "CPU", "CPU", sql: "select 1")], [s("1", "CPU", "CPU", sql: "select 2")]]
        XCTAssertEqual(SessionWaits.profiles(taken)[0].sql, "select 2")
    }

    func testNoSamplesGiveNoSessions() {
        XCTAssertTrue(SessionWaits.profiles([]).isEmpty)
        XCTAssertTrue(SessionWaits.profiles([[], []]).isEmpty)
        XCTAssertEqual(SessionWaitProfile(id: "1", user: nil, database: nil, program: nil, sql: nil, activeSamples: 0, totalSamples: 0, events: [], blockedBy: []).activeShare, 0)
    }

    func testALockWaitIsReportedWithItsBlocker() {
        let taken = Array(repeating: [s("7", "Lock", "transactionid", blockedBy: "3")], count: 5)
        let issues = SessionWaits.assess(SessionWaits.profiles(taken))
        XCTAssertEqual(issues.count, 1); XCTAssertEqual(issues[0].severity, .warning)
        XCTAssertTrue(issues[0].text.contains("Session 7") && issues[0].text.contains("blocked by 3"), issues[0].text)
    }

    func testOracleApplicationClassCountsAsALock() {
        let taken = Array(repeating: [s("12,40", "Application", "enq: TX - row lock contention", blockedBy: "30")], count: 4)
        XCTAssertEqual(SessionWaits.assess(SessionWaits.profiles(taken)).count, 1)
    }

    func testAShortLockWaitIsNoise() {
        let taken = [[s("7", "Lock", "tuple")], [s("7", "CPU", "CPU")], [s("7", "CPU", "CPU")], [s("7", "CPU", "CPU")]]
        XCTAssertTrue(SessionWaits.assess(SessionWaits.profiles(taken)).isEmpty)
        XCTAssertTrue(SessionWaits.assess(SessionWaits.profiles([[s("7", "Lock", "tuple")], [s("7", "Lock", "tuple")]])).isEmpty, "two snapshots are too few")
    }

    func testAnIOBoundSessionIsReported() {
        let taken = Array(repeating: [s("8", "IO", "DataFileRead")], count: 5)
        let issues = SessionWaits.assess(SessionWaits.profiles(taken))
        XCTAssertEqual(issues.count, 1); XCTAssertTrue(issues[0].text.contains("DataFileRead"))
    }

    func testSessionsByTypeCountsTheDominantWait() {
        let taken = [[s("1", "CPU", "CPU"), s("2", "CPU", "CPU"), s("3", "IO", "DataFileRead")]]
        let by = SessionWaits.sessionsByType(SessionWaits.profiles(taken))
        XCTAssertEqual(by.first?.type, "CPU"); XCTAssertEqual(by.first?.sessions, 2)
    }

    func testTheToolIsOfferedForBothEnginesInTheMonitorGroup() {
        XCTAssertTrue(DatabaseTool.available(for: .postgres).contains(.sessionWaits))
        XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.sessionWaits))
        XCTAssertEqual(DatabaseTool.sessionWaits.group, .monitor)
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment

    func testRealPostgresShowsWhoWaitsOnWhom() async throws {
        guard env["HOLD_WAITS"] != nil, let host = env["DIRECT_PG_HOST"] else { throw XCTSkip("HOLD_WAITS / DIRECT_PG_* not set") }
        var db = DirectDatabase(); db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!; db.username = env["DIRECT_PG_USER"]!; db.name = "pg"
        let pw = env["DIRECT_PG_PASSWORD"]!
        let table = "mdba_waits_" + String(UUID().uuidString.prefix(8)).lowercased().replacingOccurrences(of: "-", with: "")
        try await PostgresDirect.withConnection(db, password: pw) { c in
            _ = try await PostgresDirect.rows(c, "CREATE TABLE \(table) (n int)"); _ = try await PostgresDirect.rows(c, "INSERT INTO \(table) VALUES (1)")
        }
        // the holder keeps a row lock; the waiter wants the same row
        let holder = Task { try await PostgresDirect.withConnection(db, password: pw) { c in
            _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "UPDATE \(table) SET n = 2")
            _ = try await PostgresDirect.rows(c, "SELECT pg_sleep(12)"); _ = try await PostgresDirect.rows(c, "ROLLBACK")
        } }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let waiter = Task { try await PostgresDirect.withConnection(db, password: pw) { c in
            _ = try await PostgresDirect.rows(c, "SET application_name = 'mdba-waiter'"); _ = try await PostgresDirect.rows(c, "UPDATE \(table) SET n = 3") } }
        defer { holder.cancel(); waiter.cancel() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let profiles = try await PostgresDirect.sessionWaits(db, password: pw, samples: 5, intervalMs: 200)
        let w = profiles.first { $0.program == "mdba-waiter" }
        XCTAssertNotNil(w, "the waiting session is listed: \(profiles)")
        XCTAssertEqual(w?.dominant?.waitType, "Lock"); XCTAssertEqual(w?.dominant?.waitEvent, "transactionid")
        XCTAssertEqual(w?.blockedBy.count, 1, "blocked by the holder's pid")
        XCTAssertFalse(SessionWaits.assess(profiles).isEmpty)
        holder.cancel(); waiter.cancel(); _ = await holder.result; _ = await waiter.result
        try await PostgresDirect.withConnection(db, password: pw) { c in _ = try await PostgresDirect.rows(c, "DROP TABLE \(table)") }
    }

    func testRealOracleShowsWhoWaitsOnWhom() async throws {
        guard env["HOLD_WAITS"] != nil, let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("HOLD_WAITS / DIRECT_ORA_* not set") }
        var db = DirectDatabase(); db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!; db.name = "ora"
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let table = "MDBA_WAITS_" + String(UUID().uuidString.prefix(8)).uppercased().replacingOccurrences(of: "-", with: "")
        try await OracleDirect.withConnection(db, password: pw) { c in
            _ = try await OracleDirect.rows(c, "CREATE TABLE \(table) (n NUMBER)"); _ = try await OracleDirect.rows(c, "INSERT INTO \(table) VALUES (1)"); _ = try await OracleDirect.rows(c, "COMMIT")
        }
        let holder = Task { try await OracleDirect.withConnection(db, password: pw) { c in
            _ = try await OracleDirect.rows(c, "UPDATE \(table) SET n = 2"); _ = try await OracleDirect.rows(c, "BEGIN DBMS_SESSION.SLEEP(12); END;"); _ = try await OracleDirect.rows(c, "ROLLBACK")
        } }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let waiter = Task { try await OracleDirect.withConnection(db, password: pw) { c in _ = try await OracleDirect.rows(c, "UPDATE \(table) SET n = 3") } }
        defer { holder.cancel(); waiter.cancel() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let profiles = try await OracleDirect.sessionWaits(db, password: pw, samples: 5, intervalMs: 200)
        let w = profiles.first { $0.dominant?.waitType == "Application" }
        XCTAssertNotNil(w, "the session waiting for the row lock is listed: \(profiles)")
        XCTAssertTrue(w?.dominant?.waitEvent.contains("row lock") ?? false, "\(String(describing: w?.dominant))")
        XCTAssertEqual(w?.blockedBy.count, 1, "blocked by the holder's sid")
        XCTAssertFalse(SessionWaits.assess(profiles).isEmpty)
        holder.cancel(); waiter.cancel(); _ = await holder.result; _ = await waiter.result
        try await OracleDirect.withConnection(db, password: pw) { c in _ = try await OracleDirect.rows(c, "DROP TABLE \(table) PURGE") }
    }
}
