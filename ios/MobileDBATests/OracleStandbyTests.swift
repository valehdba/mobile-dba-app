import XCTest
@testable import MobileDBA

final class OracleStandbyTests: XCTestCase {
    func testIntervalTextBecomesSeconds() {
        XCTAssertEqual(StandbyRules.intervalSeconds("+00 00:00:00"), 0)
        XCTAssertEqual(StandbyRules.intervalSeconds("+00 00:05:30"), 330)
        XCTAssertEqual(StandbyRules.intervalSeconds("+01 02:03:04"), 86400 + 7200 + 180 + 4)
        XCTAssertEqual(StandbyRules.intervalSeconds("-00 00:00:10"), -10)
        XCTAssertNil(StandbyRules.intervalSeconds(""))
        XCTAssertNil(StandbyRules.intervalSeconds("garbage here!"))
        XCTAssertNil(StandbyRules.intervalSeconds("00 00:05:30"), "no sign: not an Oracle interval")
    }

    private func group(_ name: String = "DATA", state: String = "MOUNTED", total: Int64 = 1000, free: Int64 = 500, usable: Int64? = 400, offline: Int = 0) -> ASMDiskGroup {
        ASMDiskGroup(name: name, state: state, redundancy: "NORMAL", totalMB: total, freeMB: free, usableFileMB: usable, requiredMirrorFreeMB: nil, offlineDisks: offline)
    }
    private func dg(role: String = "PRIMARY", mode: String = "MAXIMUM PERFORMANCE", stats: [DataGuardStat] = [], mrp: String? = nil, gaps: Int = 0, errors: [String] = []) -> DataGuardInfo {
        DataGuardInfo(role: role, protectionMode: mode, switchoverStatus: "NOT ALLOWED", stats: stats, recoveryProcess: mrp, archiveGaps: gaps, destinationErrors: errors)
    }

    func testAsmSpaceThresholds() {
        XCTAssertTrue(StandbyRules.assess(asm: [group()], guardInfo: nil).isEmpty)
        let warn = StandbyRules.assess(asm: [group(usable: 150)], guardInfo: nil)
        XCTAssertEqual(warn.map(\.severity), [.warning])
        XCTAssertTrue(warn[0].text.contains("15 %"))
        XCTAssertEqual(StandbyRules.assess(asm: [group(usable: 50)], guardInfo: nil).map(\.severity), [.critical])
        XCTAssertTrue(StandbyRules.assess(asm: [group(usable: -20)], guardInfo: nil)[0].text.contains("rebuild"), "negative usable space: cannot survive a disk failure")
    }

    func testAsmFallsBackToFreeSpaceWhenUsableIsUnknown() {
        XCTAssertEqual(StandbyRules.assess(asm: [group(free: 50, usable: nil)], guardInfo: nil).map(\.severity), [.critical])
        XCTAssertTrue(StandbyRules.assess(asm: [group(free: 900, usable: nil)], guardInfo: nil).isEmpty)
    }

    func testAsmOfflineDisksAndDismountedGroups() {
        XCTAssertEqual(StandbyRules.assess(asm: [group(offline: 2)], guardInfo: nil).first?.severity, .critical)
        let dismounted = StandbyRules.assess(asm: [group(state: "DISMOUNTED")], guardInfo: nil)
        XCTAssertEqual(dismounted.count, 1, "no space finding for a group that is not mounted")
        XCTAssertTrue(dismounted[0].text.contains("dismounted"))
        XCTAssertEqual(group(total: 0, free: 0).usedFraction, 0)
    }

    func testDataGuardLagThresholds() {
        func lag(_ v: String) -> [HealthIssue] { StandbyRules.assess(asm: [], guardInfo: dg(role: "PHYSICAL STANDBY", stats: [DataGuardStat(name: "apply lag", value: v)], mrp: "APPLYING_LOG")) }
        XCTAssertTrue(lag("+00 00:00:20").isEmpty)
        XCTAssertEqual(lag("+00 00:10:00").map(\.severity), [.warning])
        XCTAssertEqual(lag("+00 02:00:00").map(\.severity), [.critical])
        XCTAssertTrue(lag("").isEmpty, "a lag Oracle has not computed is not a problem by itself")
        let finish = [DataGuardStat(name: "apply finish time", value: "+00 05:00:00")]
        XCTAssertTrue(StandbyRules.assess(asm: [], guardInfo: dg(role: "PHYSICAL STANDBY", stats: finish, mrp: "X")).isEmpty, "only lags are judged")
    }

    func testGapsShippingErrorsAndStoppedRecovery() {
        let issues = StandbyRules.assess(asm: [], guardInfo: dg(role: "PHYSICAL STANDBY", mrp: nil, gaps: 3, errors: ["LOG_ARCHIVE_DEST_2: ORA-12541"]))
        XCTAssertEqual(issues.filter { $0.severity == .critical }.count, 2)
        XCTAssertTrue(issues.contains { $0.text.contains("No managed recovery") })
        XCTAssertEqual(issues.first?.severity, .critical, "worst first")
        XCTAssertTrue(StandbyRules.assess(asm: [], guardInfo: dg(role: "PRIMARY")).isEmpty, "a primary needs no recovery process")
    }

    func testConfiguredDetection() {
        XCTAssertFalse(dg().configured)
        XCTAssertTrue(dg(role: "PHYSICAL STANDBY").configured)
        XCTAssertTrue(dg(mode: "MAXIMUM AVAILABILITY").configured)
        XCTAssertTrue(dg(stats: [DataGuardStat(name: "transport lag", value: "+00 00:00:01")]).configured)
    }

    // MARK: a real Oracle (a stand-alone Free database: no ASM, no standby)

    func testRealOracleWithoutAsmOrStandbyReportsThatCleanly() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("DIRECT_ORA_* not set") }
        var db = DirectDatabase()
        db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!
        let r = try await OracleDirect.standbyReport(db, password: env["DIRECT_ORA_PASSWORD"]!)
        XCTAssertTrue(r.asm.isEmpty, "no ASM on Oracle Free")
        let info = try XCTUnwrap(r.guardInfo)
        XCTAssertEqual(info.role, "PRIMARY")
        XCTAssertFalse(info.configured)
        XCTAssertEqual(info.archiveGaps, 0)
        XCTAssertTrue(StandbyRules.assess(asm: r.asm, guardInfo: info).isEmpty)
        XCTAssertTrue(r.notes.isEmpty, "\(r.notes)")
    }
}
