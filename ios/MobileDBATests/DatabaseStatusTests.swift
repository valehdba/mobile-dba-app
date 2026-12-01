import XCTest
@testable import MobileDBA

final class DatabaseStatusTests: XCTestCase {
    private func quick(connections: Int = 10, max: Int = 100, idleTx: Double? = nil, blocked: Int = 0, blockedWait: Double? = nil, xid: Int64? = 100_000,
                       failures: Int64 = 0, lastFailure: Date? = nil, lastArchived: Date? = nil) -> PostgresQuick {
        PostgresQuick(connections: connections, maxConnections: max, idleInTransactionSeconds: idleTx, blockedCount: blocked, longestBlockedSeconds: blockedWait,
                      oldestXidAge: xid, archiverFailures: failures, lastFailure: lastFailure, lastArchived: lastArchived, inRecovery: false)
    }

    // MARK: PostgreSQL rules

    func testAQuietServerHasNothingToReport() {
        XCTAssertEqual(PostgresHealth.assess(quick()), [])
    }

    func testConnectionThresholds() {
        func sev(_ n: Int) -> Severity? { PostgresHealth.assess(quick(connections: n)).first?.severity }
        XCTAssertNil(sev(79))
        XCTAssertEqual(sev(80), .warning)
        XCTAssertEqual(sev(89), .warning)
        XCTAssertEqual(sev(90), .critical)
        XCTAssertEqual(PostgresHealth.assess(quick(connections: 5, max: 0)), [], "no division by zero")
        XCTAssertTrue(PostgresHealth.assess(quick(connections: 95)).first?.text.contains("95 of 100") ?? false)
    }

    func testIdleInTransactionThresholds() {
        func sev(_ s: Double?) -> Severity? { PostgresHealth.assess(quick(idleTx: s)).first?.severity }
        XCTAssertNil(sev(nil))
        XCTAssertNil(sev(299))
        XCTAssertEqual(sev(300), .warning)
        XCTAssertEqual(sev(1799), .warning)
        XCTAssertEqual(sev(1800), .critical)
        XCTAssertTrue(PostgresHealth.assess(quick(idleTx: 3 * 3600)).first?.text.contains("3h") ?? false)
    }

    func testBlockedSessionThresholds() {
        func sev(_ wait: Double?, count: Int = 2) -> Severity? { PostgresHealth.assess(quick(blocked: count, blockedWait: wait)).first?.severity }
        XCTAssertNil(sev(29), "a brief wait is normal locking")
        XCTAssertEqual(sev(30), .warning)
        XCTAssertEqual(sev(300), .critical)
        XCTAssertNil(sev(500, count: 0), "no blocked sessions, nothing to say")
        XCTAssertNil(sev(nil))
        XCTAssertTrue(PostgresHealth.assess(quick(blocked: 1, blockedWait: 60)).first?.text.hasPrefix("1 blocked session,") ?? false)
        XCTAssertTrue(PostgresHealth.assess(quick(blocked: 3, blockedWait: 60)).first?.text.hasPrefix("3 blocked sessions,") ?? false)
    }

    func testTransactionIdAgeThresholds() {
        func sev(_ age: Int64?) -> Severity? { PostgresHealth.assess(quick(xid: age)).first?.severity }
        XCTAssertNil(sev(nil))
        XCTAssertNil(sev(999_999_999))
        XCTAssertEqual(sev(1_000_000_000), .warning)
        XCTAssertEqual(sev(1_500_000_000), .critical)
        XCTAssertTrue(PostgresHealth.assess(quick(xid: 1_600_000_000)).first?.text.contains("1600 million") ?? false)
    }

    func testArchiverFailingMeansTheLastFailureIsNewerThanTheLastSuccess() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(quick().archiverFailing, "never failed")
        XCTAssertFalse(quick(failures: 3, lastFailure: t, lastArchived: t.addingTimeInterval(60)).archiverFailing, "it failed once but archived since")
        XCTAssertTrue(quick(failures: 3, lastFailure: t.addingTimeInterval(60), lastArchived: t).archiverFailing)
        XCTAssertTrue(quick(failures: 1, lastFailure: t, lastArchived: nil).archiverFailing, "failed and never succeeded")
        XCTAssertEqual(PostgresHealth.assess(quick(failures: 3, lastFailure: t, lastArchived: nil)).first?.severity, .critical)
        XCTAssertEqual(PostgresHealth.assess(quick(failures: 3, lastFailure: t, lastArchived: t.addingTimeInterval(5))), [])
    }

    func testCustomThresholdsAndWorstFirst() {
        var th = PostgresHealth.Thresholds()
        th.idleInTransactionWarn = 1; th.idleInTransactionCritical = 2
        XCTAssertEqual(PostgresHealth.assess(quick(idleTx: 3), th).first?.severity, .critical)
        let issues = PostgresHealth.assess(quick(connections: 85, idleTx: 400, xid: 1_600_000_000))
        XCTAssertEqual(issues.map(\.severity), issues.map(\.severity).sorted(by: >))
        XCTAssertEqual(issues.count, 3)
        XCTAssertEqual(issues.first?.severity, .critical)
    }

    // MARK: status

    func testLevelsFollowTheWorstIssue() {
        func level(_ issues: [HealthIssue], _ kind: DatabaseStatus.Kind = .checked) -> DatabaseStatus.Level { DatabaseStatus(kind: kind, issues: issues).level }
        XCTAssertEqual(level([]), .healthy)
        XCTAssertEqual(level([HealthIssue(severity: .warning, text: "w")]), .warning)
        XCTAssertEqual(level([HealthIssue(severity: .warning, text: "w"), HealthIssue(severity: .critical, text: "c")]), .critical)
        XCTAssertEqual(level([], .checking), .checking)
        XCTAssertEqual(level([], .unreachable("x")), .unreachable)
        XCTAssertEqual(level([], .limited("y")), .limited)
        XCTAssertEqual(DatabaseStatus().level, .checking, "a database nobody has looked at yet")
    }

    func testTheSummaryNamesTheWorstProblemAndCountsTheRest() {
        XCTAssertEqual(DatabaseStatus(kind: .checked).summary, "Healthy")
        XCTAssertEqual(DatabaseStatus(kind: .checking).summary, "Checking…")
        let one = DatabaseStatus(kind: .checked, issues: [HealthIssue(severity: .warning, text: "Archive log mode is off")])
        XCTAssertEqual(one.summary, "Archive log mode is off")
        let many = DatabaseStatus(kind: .checked, issues: [HealthIssue(severity: .warning, text: "minor"), HealthIssue(severity: .critical, text: "major"), HealthIssue(severity: .warning, text: "other")])
        XCTAssertEqual(many.summary, "major (+2 more)")
        XCTAssertTrue(DatabaseStatus(kind: .unreachable("connection refused")).summary.hasPrefix("Unreachable: connection refused"))
        XCTAssertTrue(DatabaseStatus(kind: .limited("Grant SELECT_CATALOG_ROLE")).summary.contains("SELECT_CATALOG_ROLE"))
    }

    func testErrorsBecomeUnreachableExceptAMissingGrant() {
        let grant = DatabaseStatus.from(error: BackendError.privilege("Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;"))
        XCTAssertEqual(grant.level, .limited, "the database answered: it is reachable, just not fully readable")
        XCTAssertNotNil(grant.checkedAt)
        let timeout = DatabaseStatus.from(error: BackendError.timeout(20))
        XCTAssertEqual(timeout.level, .unreachable)
        XCTAssertTrue(timeout.summary.contains("20 seconds"))
        XCTAssertEqual(DatabaseStatus.from(error: BackendError.invalid("This database was removed.")).level, .unreachable)
        let multi = DatabaseStatus.from(error: BackendError.invalid("driver detail\nWhat to do about it."))
        XCTAssertFalse(multi.summary.contains("\n"), "one line on the row")
        XCTAssertEqual(multi.summary, "Unreachable: What to do about it.", "the plain-language hint wins over the driver detail")
        let server = DatabaseStatus.reason(for: BackendError.invalid("Oracle says: ORA-01017: invalid username/password; logon denied\nIf this is SYS, also check Connect as."))
        XCTAssertTrue(server.hasPrefix("Oracle says: ORA-01017"), "the server's own message is kept: \(server)")
        XCTAssertTrue(server.hasSuffix("check Connect as."), "and the hint follows it")
        let long = DatabaseStatus.reason(for: BackendError.invalid(String(repeating: "x", count: 400)))
        XCTAssertEqual(long.count, 160)
        XCTAssertTrue(long.hasSuffix("..."))
        XCTAssertEqual(DatabaseStatus.reason(for: BackendError.invalid("short")), "short")
    }

    // MARK: schedule

    func testRefreshesAreThrottled() {
        let now = Date()
        XCTAssertTrue(StatusSchedule.isDue(last: nil, now: now, force: false), "never checked")
        XCTAssertFalse(StatusSchedule.isDue(last: now.addingTimeInterval(-5), now: now, force: false))
        XCTAssertTrue(StatusSchedule.isDue(last: now.addingTimeInterval(-15), now: now, force: false))
        XCTAssertTrue(StatusSchedule.isDue(last: now.addingTimeInterval(-5), now: now, force: true), "pull to refresh overrides the throttle")
        XCTAssertFalse(StatusSchedule.isDue(last: now.addingTimeInterval(-0.2), now: now, force: true), "but not several times in one second")
    }
}
