import XCTest
@testable import MobileDBA

/// The Oracle health rules with no database: thresholds, what counts as a problem, and how entries are classified.
final class OracleHealthTests: XCTestCase {
    private let gib: Int64 = 1_073_741_824

    private func health(status: String = "OPEN", openMode: String = "READ WRITE", role: String = "PRIMARY", logMode: String = "ARCHIVELOG",
                        sessions: LimitUsage? = nil, processes: LimitUsage? = nil, fra: RecoveryArea? = nil,
                        backupAge: Double? = 3600, backupsReadable: Bool = true) -> InstanceHealth {
        InstanceHealth(instanceName: "FREE", version: "23.0.0.0.0", host: "db1", status: status, uptimeSeconds: 100_000, databaseName: "FREE",
                       openMode: openMode, role: role, logMode: logMode, sessions: sessions, processes: processes, recoveryArea: fra,
                       invalidObjects: 0, problemAccounts: 0, lastBackupAgeSeconds: backupAge, backupsReadable: backupsReadable)
    }

    private func fra(used: Int64, reclaimable: Int64 = 0, limit: Int64 = 100) -> RecoveryArea {
        RecoveryArea(name: "/fra", limitBytes: limit * gib, usedBytes: used * gib, reclaimableBytes: reclaimable * gib, files: 10)
    }

    // MARK: limits

    func testSessionAndProcessThresholds() {
        func sev(_ current: Int, of limit: Int?) -> Severity { LimitUsage(name: "sessions", current: current, peak: current, limit: limit).severity }
        XCTAssertEqual(sev(79, of: 100), .ok)
        XCTAssertEqual(sev(80, of: 100), .warning)
        XCTAssertEqual(sev(89, of: 100), .warning)
        XCTAssertEqual(sev(90, of: 100), .critical)
        XCTAssertEqual(sev(500, of: nil), .ok)        // UNLIMITED
        XCTAssertEqual(sev(5, of: 0), .ok)            // no division by zero
    }

    func testRecoveryAreaCountsReclaimableSpaceAsFree() {
        XCTAssertEqual(fra(used: 90).severity, .warning)
        XCTAssertEqual(fra(used: 90, reclaimable: 40).severity, .ok)            // 50 % really in use
        XCTAssertEqual(fra(used: 96).severity, .critical)
        XCTAssertEqual(fra(used: 84).severity, .ok)
        XCTAssertEqual(fra(used: 85).severity, .warning)
        XCTAssertEqual(fra(used: 10, limit: 0).fraction, 0)                      // not configured with a limit
    }

    // MARK: assess

    func testAHealthyDatabaseHasNothingToReport() {
        XCTAssertEqual(OracleHealth.assess(health(sessions: LimitUsage(name: "sessions", current: 10, peak: 20, limit: 300))), [])
        XCTAssertEqual(OracleHealth.overall(health()), .ok)
    }

    func testEachRuleReportsItself() {
        XCTAssertEqual(OracleHealth.assess(health(status: "MOUNTED")).first?.severity, .critical)
        XCTAssertTrue(OracleHealth.assess(health(openMode: "MOUNTED")).contains { $0.text.contains("only mounted") })
        XCTAssertTrue(OracleHealth.assess(health(sessions: LimitUsage(name: "sessions", current: 95, peak: 95, limit: 100))).contains { $0.severity == .critical && $0.text.contains("Sessions") })
        XCTAssertTrue(OracleHealth.assess(health(processes: LimitUsage(name: "processes", current: 85, peak: 85, limit: 100))).contains { $0.severity == .warning && $0.text.contains("Processes") })
        XCTAssertTrue(OracleHealth.assess(health(fra: fra(used: 97))).contains { $0.severity == .critical && $0.text.contains("ORA-19809") })
        XCTAssertTrue(OracleHealth.assess(health(logMode: "NOARCHIVELOG")).contains { $0.severity == .warning && $0.text.contains("Archive log") })
    }

    func testAFailingArchiveDestinationIsCritical() {
        var h = health()
        h.archiveErrors = ["LOG_ARCHIVE_DEST_1: ORA-19809: limit exceeded for recovery files"]
        let issues = OracleHealth.assess(h)
        XCTAssertEqual(issues.first?.severity, .critical)
        XCTAssertTrue(issues.first?.text.contains("ORA-19809") ?? false)
        XCTAssertTrue(issues.first?.text.contains("ORA-00257") ?? false)
        XCTAssertEqual(OracleHealth.assess(health()), [], "no archive errors, no issue")
    }

    func testNoArchivelogOnAStandbyIsNotFlagged() {
        XCTAssertFalse(OracleHealth.assess(health(role: "PHYSICAL STANDBY", logMode: "NOARCHIVELOG")).contains { $0.text.contains("Archive log") })
    }

    func testBackupAgeRules() {
        XCTAssertEqual(OracleHealth.assess(health(backupAge: 3600)), [])
        XCTAssertEqual(OracleHealth.assess(health(backupAge: 3 * 86400)).first?.severity, .warning)
        XCTAssertEqual(OracleHealth.assess(health(backupAge: 8 * 86400)).first?.severity, .critical)
        XCTAssertTrue(OracleHealth.assess(health(backupAge: nil)).contains { $0.severity == .warning && $0.text.contains("No successful RMAN backup") })
        XCTAssertEqual(OracleHealth.assess(health(backupAge: nil, backupsReadable: false)), [], "an unreadable view is not a missing backup")
    }

    func testWorstFirstAndOverall() {
        let h = health(logMode: "NOARCHIVELOG", fra: fra(used: 97), backupAge: nil)
        let issues = OracleHealth.assess(h)
        XCTAssertEqual(issues.map(\.severity), issues.map(\.severity).sorted(by: >))
        XCTAssertEqual(issues.first?.severity, .critical)
        XCTAssertEqual(OracleHealth.overall(h), .critical)
    }

    func testDurationText() {
        XCTAssertEqual(OracleHealth.duration(30), "30s")
        XCTAssertEqual(OracleHealth.duration(125), "2m")
        XCTAssertEqual(OracleHealth.duration(3 * 3600 + 12 * 60), "3h 12m")
        XCTAssertEqual(OracleHealth.duration(2 * 86400 + 5 * 3600), "2d 5h")
        XCTAssertEqual(OracleHealth.duration(-5), "0s")
    }

    // MARK: alert log, RMAN, long ops

    func testAlertSeverity() {
        XCTAssertEqual(AlertEntry(id: 1, time: nil, text: "ORA-00600: internal error code").severity, .critical)
        XCTAssertEqual(AlertEntry(id: 2, time: nil, text: "ORA-07445: exception encountered").severity, .critical)
        XCTAssertEqual(AlertEntry(id: 3, time: nil, text: "ORA-19809: limit exceeded for recovery files").severity, .critical)
        XCTAssertEqual(AlertEntry(id: 4, time: nil, text: "ORA-01555: snapshot too old").severity, .warning)
        XCTAssertEqual(AlertEntry(id: 5, time: nil, text: "TNS-12535: operation timed out").severity, .warning)
    }

    func testAlertTimesKeepTheirFraction() throws {
        let a = try XCTUnwrap(AlertEntry.parseTime("2026-12-01T14:54:30.072Z"))
        let b = try XCTUnwrap(AlertEntry.parseTime("2026-12-01T14:54:30.594Z"))
        XCTAssertEqual(b.timeIntervalSince(a), 0.522, accuracy: 0.001, ".072 must not become .72")
        XCTAssertEqual(a.timeIntervalSince1970, 1796136870.072, accuracy: 0.001)
        XCTAssertNil(AlertEntry.parseTime(nil))
        XCTAssertNil(AlertEntry.parseTime("not a time"))
    }

    func testBackupJobSeverity() {
        func job(_ s: String) -> BackupJob { BackupJob(id: 1, status: s, inputType: "DB FULL", start: nil, elapsedSeconds: 60, outputBytes: 1) }
        XCTAssertEqual(job("COMPLETED").severity, .ok)
        XCTAssertEqual(job("COMPLETED WITH WARNINGS").severity, .warning)
        XCTAssertEqual(job("COMPLETED WITH ERRORS").severity, .critical)
        XCTAssertEqual(job("FAILED").severity, .critical)
        XCTAssertTrue(job("RUNNING WITH WARNINGS").isRunning)
    }

    func testLongOperationFraction() {
        func op(_ done: Int64, _ total: Int64) -> LongOperation {
            LongOperation(id: "1,2", user: nil, operation: "Table Scan", target: nil, done: done, total: total, units: "Blocks", remainingSeconds: 1, elapsedSeconds: 1, message: nil)
        }
        XCTAssertEqual(op(50, 200).fraction, 0.25, accuracy: 1e-9)
        XCTAssertEqual(op(300, 200).fraction, 1)       // never above 100 %
        XCTAssertEqual(op(5, 0).fraction, 0)           // no division by zero
    }

    // MARK: accounts

    func testAccountStatusesAndTheUnlockScript() {
        func acct(_ s: String, _ name: String = "APP_USER") -> AccountIssue { AccountIssue(username: name, status: s, lockDate: nil, expiryDate: nil, profile: "DEFAULT") }
        XCTAssertEqual(acct("LOCKED").unlockScript, "ALTER USER \"APP_USER\" ACCOUNT UNLOCK;")
        XCTAssertEqual(acct("LOCKED(TIMED)").unlockScript, "ALTER USER \"APP_USER\" ACCOUNT UNLOCK;")
        XCTAssertEqual(acct("EXPIRED & LOCKED").unlockScript, "ALTER USER \"APP_USER\" ACCOUNT UNLOCK;")
        XCTAssertNil(acct("EXPIRED").unlockScript, "an expired (not locked) account needs a new password, not an unlock")
        XCTAssertNil(acct("OPEN").unlockScript)
        XCTAssertNil(acct("LOCKED", "BAD\"; DROP USER X; --").unlockScript, "a name that is not a plain identifier gets no script")
        XCTAssertTrue(acct("EXPIRED(GRACE)").isExpired)
        XCTAssertFalse(acct("EXPIRED(GRACE)").isLocked)
        XCTAssertEqual(acct("OPEN").severity, .ok)
        XCTAssertEqual(acct("LOCKED").severity, .warning)
    }

    // MARK: Oracle wait summary reuses the PostgreSQL summarizer

    func testOracleWaitClassesGetTheirOwnHints() {
        let samples = [[Analysis.WaitSample(waitType: "Application", waitEvent: "enq: TX - row lock contention", sessions: 2),
                        Analysis.WaitSample(waitType: "CPU", waitEvent: "CPU", sessions: 1)]]
        let summary = Analysis.summarizeWaits(samples, intervalMs: 200, hints: Analysis.oracleWaitHints)
        XCTAssertEqual(summary.groups.first?.waitType, "Application")
        XCTAssertTrue(summary.groups.first?.hint.contains("row lock") ?? false)
        XCTAssertEqual(summary.groups.first?.avgSessions, 2)
        // the default (PostgreSQL) hints are untouched
        XCTAssertEqual(Analysis.summarizeWaits(samples, intervalMs: 200).groups.first?.hint, "Other wait event.")
    }
}
