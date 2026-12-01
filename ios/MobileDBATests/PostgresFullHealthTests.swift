import XCTest
@testable import MobileDBA

final class PostgresFullHealthTests: XCTestCase {
    private func quick() -> PostgresQuick {
        PostgresQuick(connections: 10, maxConnections: 100, idleInTransactionSeconds: nil, blockedCount: 0, longestBlockedSeconds: nil, oldestXidAge: 1000,
                      archiverFailures: 0, lastFailure: nil, lastArchived: nil, inRecovery: false)
    }

    private func health(oldestXact: Double? = nil, prepared: Int = 0, preparedAge: Double? = nil, cache: Double? = 0.99, blocks: Int64 = 1_000_000,
                        autovacuum: Bool = true, dead: [PGDeadTable] = [], replication: ReplicationStatus? = nil, q: PostgresQuick? = nil) -> PostgresFullHealth {
        PostgresFullHealth(version: "PostgreSQL 18.3", startedAt: nil, uptimeSeconds: 1000, quick: q ?? quick(), connections: PGConnections(active: 1, idle: 9),
                           databases: [], oldestTransactionSeconds: oldestXact, preparedTransactions: prepared, oldestPreparedSeconds: preparedAge,
                           cacheHitFraction: cache, blocksRead: blocks, deadlocks: 0, deadTables: dead, autovacuumOn: autovacuum, walBytes: nil,
                           replication: replication, seesAllSessions: true)
    }

    private func table(_ name: String = "orders", live: Int64, dead: Int64) -> PGDeadTable { PGDeadTable(schema: "public", table: name, live: live, dead: dead, lastAutovacuum: nil) }

    func testAHealthyServerHasNothingToReport() {
        XCTAssertEqual(PostgresHealth.assess(health()), [])
        XCTAssertEqual(PostgresHealth.overall(health()), .ok)
    }

    func testTheQuickRulesAreIncluded() {
        var q = quick()
        q = PostgresQuick(connections: 95, maxConnections: 100, idleInTransactionSeconds: nil, blockedCount: 0, longestBlockedSeconds: nil, oldestXidAge: 1000,
                          archiverFailures: 0, lastFailure: nil, lastArchived: nil, inRecovery: false)
        XCTAssertEqual(PostgresHealth.assess(health(q: q)).first?.severity, .critical)
        XCTAssertTrue(PostgresHealth.assess(health(q: q)).first?.text.hasPrefix("Connections:") ?? false)
    }

    func testOldestTransactionThresholds() {
        func sev(_ s: Double?) -> Severity? { PostgresHealth.assess(health(oldestXact: s)).first?.severity }
        XCTAssertNil(sev(nil))
        XCTAssertNil(sev(3599))
        XCTAssertEqual(sev(3600), .warning)
        XCTAssertEqual(sev(6 * 3600 - 1), .warning)
        XCTAssertEqual(sev(6 * 3600), .critical)
        XCTAssertTrue(PostgresHealth.assess(health(oldestXact: 2 * 3600 + 300)).first?.text.contains("2h 5m") ?? false)
    }

    func testPreparedTransactionThresholds() {
        func sev(_ n: Int, _ age: Double?) -> Severity? { PostgresHealth.assess(health(prepared: n, preparedAge: age)).first?.severity }
        XCTAssertNil(sev(0, 99999), "none prepared")
        XCTAssertNil(sev(2, 59), "a fresh one is a normal two-phase commit in flight")
        XCTAssertEqual(sev(1, 3600), .warning)
        XCTAssertEqual(sev(1, 24 * 3600), .critical)
        XCTAssertNil(sev(1, nil))
        XCTAssertTrue(PostgresHealth.assess(health(prepared: 1, preparedAge: 7200)).first?.text.hasPrefix("1 prepared transaction left") ?? false)
        XCTAssertTrue(PostgresHealth.assess(health(prepared: 3, preparedAge: 7200)).first?.text.hasPrefix("3 prepared transactions left") ?? false)
    }

    func testAutovacuumOffIsAWarning() {
        let issues = PostgresHealth.assess(health(autovacuum: false))
        XCTAssertEqual(issues.map(\.severity), [.warning])
        XCTAssertTrue(issues[0].text.contains("Autovacuum is switched off"))
    }

    func testCacheHitNeedsEnoughTrafficToCount() {
        func sev(_ hit: Double?, blocks: Int64 = 1_000_000) -> Severity? { PostgresHealth.assess(health(cache: hit, blocks: blocks)).first?.severity }
        XCTAssertNil(sev(0.95))
        XCTAssertNil(sev(0.90), "exactly 90 % is not below it")
        XCTAssertEqual(sev(0.89), .warning)
        XCTAssertNil(sev(0.50, blocks: 99_999), "a handful of requests says nothing")
        XCTAssertNil(sev(nil), "no data yet")
        XCTAssertTrue(PostgresHealth.assess(health(cache: 0.5)).first?.text.contains("50 %") ?? false)
    }

    func testDeadRowThresholds() {
        func sev(live: Int64, dead: Int64) -> Severity? { PostgresHealth.assess(health(dead: [table(live: live, dead: dead)])).first?.severity }
        XCTAssertNil(sev(live: 100, dead: 50), "most of a tiny table is dead, but nothing is wasted")
        XCTAssertNil(sev(live: 1_000_000, dead: 100_000), "a big table, 9 % dead")
        XCTAssertEqual(sev(live: 40_000, dead: 10_000), .warning, "20 %, 10,000 rows")
        XCTAssertNil(sev(live: 40_002, dead: 9_999), "just under the row minimum")
        XCTAssertEqual(sev(live: 100_000, dead: 100_000), .critical, "50 %, 100,000 rows")
        XCTAssertEqual(sev(live: 150_000, dead: 99_999), .warning, "critical needs 100,000 dead rows")
    }

    func testTheWorstTableIsNamedAndTheRestCounted() {
        let issues = PostgresHealth.assess(health(dead: [table("a", live: 10_000, dead: 50_000), table("b", live: 20_000, dead: 20_000), table("c", live: 500, dead: 9)]))
        XCTAssertEqual(issues.count, 1)
        XCTAssertTrue(issues[0].text.hasPrefix("public.a is 83 % dead rows"), issues[0].text)
        XCTAssertTrue(issues[0].text.contains("and 1 more tables need vacuum"), issues[0].text)
    }

    func testReplicationProblemsAreReportedWithTheirSeverityAndDetail() {
        let slot = SlotInfo(slotName: "analytics_old", slotType: "physical", active: false, retainedBytes: 3_000_000_000, walStatus: "reserved", safeWalSize: nil,
                            severity: .warning, issues: ["slot is inactive"])
        let r = ReplicationStatus(role: "primary", severity: .warning, replicas: [], slots: [slot], standby: nil, missing: [])
        let issues = PostgresHealth.assess(health(replication: r))
        XCTAssertEqual(issues.first?.severity, .warning)
        XCTAssertEqual(issues.first?.text, "Replication: slot analytics_old: slot is inactive")
        let ok = ReplicationStatus(role: "primary", severity: .ok, replicas: [], slots: [], standby: nil, missing: [])
        XCTAssertEqual(PostgresHealth.assess(health(replication: ok)), [])
        XCTAssertEqual(PostgresHealth.replicationDetail(ReplicationStatus(role: "primary", severity: .critical, replicas: [], slots: [], standby: nil, missing: [])), "see the Replication screen")
    }

    func testIssuesAreWorstFirst() {
        let issues = PostgresHealth.assess(health(oldestXact: 7 * 3600, autovacuum: false, dead: [table(live: 40_000, dead: 10_000)]))
        XCTAssertEqual(issues.map(\.severity), issues.map(\.severity).sorted(by: >))
        XCTAssertEqual(issues.first?.severity, .critical)
        XCTAssertEqual(issues.count, 3)
        XCTAssertEqual(PostgresHealth.overall(health(oldestXact: 7 * 3600)), .critical)
    }

    func testCustomThresholds() {
        var t = PostgresHealth.FullThresholds()
        t.oldestTransactionWarn = 1; t.oldestTransactionCritical = 2
        XCTAssertEqual(PostgresHealth.assess(health(oldestXact: 3), t).first?.severity, .critical)
    }

    func testDatabaseAgeAndDeadFractions() {
        XCTAssertEqual(PGDatabaseAge(name: "x", xidAge: 1_050_000_000, sizeBytes: nil).wraparoundFraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(PGDatabaseAge(name: "x", xidAge: 5_000_000_000, sizeBytes: nil).wraparoundFraction, 1, "never above 100 %")
        XCTAssertEqual(table(live: 75, dead: 25).deadFraction, 0.25, accuracy: 1e-9)
        XCTAssertEqual(table(live: 0, dead: 0).deadFraction, 0)
        XCTAssertEqual(PGConnections(active: 2, idle: 3, idleInTransaction: 1, other: 4).total, 10)
    }
}
