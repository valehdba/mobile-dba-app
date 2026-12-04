import XCTest
@testable import MobileDBA

/// F27 (the rules over what the catalog queries return) and F28 (per-database limits). Pure: the queries are in RiskIntegrationTests.
final class RiskTests: XCTestCase {
    private func texts(_ r: PGRisks, _ l: AlertLimits = .standard) -> [String] { PostgresRisks.assess(r, l).map(\.text) }
    private func seq(_ pct: Double, _ name: String = "orders_id_seq") -> PGSequenceUse { PGSequenceUse(schema: "public", name: name, dataType: "integer", fraction: pct / 100) }

    // MARK: nothing known is nothing reported

    func testNothingReadMeansNothingReported() {
        XCTAssertTrue(PostgresRisks.assess(PGRisks()).isEmpty, "a check that could not run is not a finding")
    }

    func testAllClear() {
        let r = PGRisks(invalidIndexes: [], sequences: [seq(12)], slots: [PGSlotUse(name: "s", active: true, retainedBytes: 4096, walStatus: "reserved")], replicaLagSeconds: 0.2)
        XCTAssertTrue(PostgresRisks.assess(r).isEmpty)
    }

    // MARK: archive backlog (F70)

    func testAnArchiveBacklogIsAWarningThenCritical() {
        XCTAssertTrue(texts(PGRisks(archiveBacklogSegments: 3)).isEmpty, "a few segments are normal"); XCTAssertTrue(texts(PGRisks(archiveBacklogSegments: nil)).isEmpty)
        let w = PostgresRisks.assess(PGRisks(archiveBacklogSegments: 40))
        XCTAssertEqual(w.first?.severity, .warning); XCTAssertTrue(w[0].text.contains("40 WAL segments (640.0 MiB)"), w[0].text)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(archiveBacklogSegments: 300)).first?.severity, .critical)
        var big = PGRisks(archiveBacklogSegments: 20); big.walSegmentBytes = 1_073_741_824
        XCTAssertTrue(texts(big)[0].contains("20.0 GiB"), "the segment size of the server is used")
    }

    // MARK: standby state (F69)

    func testAPausedReplayAndAStandbyThatIsNotStreamingAreWarnings() {
        let paused = PostgresRisks.assess(PGRisks(isStandby: true, replayPaused: true))
        XCTAssertEqual(paused.first?.severity, .warning); XCTAssertTrue(paused[0].text.contains("pg_wal_replay_resume()"), paused[0].text)
        let off = PostgresRisks.assess(PGRisks(isStandby: true, notStreaming: true))
        XCTAssertEqual(off.first?.severity, .warning); XCTAssertTrue(off[0].text.contains("not streaming"), off[0].text)
        XCTAssertTrue(texts(PGRisks(isStandby: true, replayPaused: false, notStreaming: false)).isEmpty); XCTAssertTrue(texts(PGRisks(isStandby: true)).isEmpty, "not checked: nothing")
    }

    // MARK: passwords about to expire (F67)

    func testAPasswordThatExpiresSoonIsAWarningAndCriticalWithinThreeDays() {
        XCTAssertTrue(texts(PGRisks(expiringRoles: [])).isEmpty); XCTAssertTrue(texts(PGRisks(expiringRoles: nil)).isEmpty)
        let w = PostgresRisks.assess(PGRisks(expiringRoles: [PGExpiringRole(name: "app", secondsLeft: 10 * 86_400)]))
        XCTAssertEqual(w.first?.severity, .warning); XCTAssertTrue(w[0].text.contains("password of user app expires in 10d"), w[0].text)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(expiringRoles: [PGExpiringRole(name: "app", secondsLeft: 86_400)])).first?.severity, .critical)
    }
    func testAnExpiredPasswordIsReportedAsExpiredAndTheSoonestComesFirst() {
        let r = PostgresRisks.assess(PGRisks(expiringRoles: [PGExpiringRole(name: "old", secondsLeft: -5 * 86_400), PGExpiringRole(name: "b", secondsLeft: 8 * 86_400), PGExpiringRole(name: "a", secondsLeft: 2 * 86_400),
                                                              PGExpiringRole(name: "c", secondsLeft: 9 * 86_400), PGExpiringRole(name: "d", secondsLeft: 12 * 86_400)]))
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r[0].severity, .critical); XCTAssertTrue(r[0].text.contains("4 users a, b, c and 1 more expires in 2d 0h (the soonest)"), r[0].text)
        XCTAssertEqual(r[1].severity, .warning); XCTAssertTrue(r[1].text.contains("password of user old expired 5d 0h ago"), r[1].text)
    }

    // MARK: autovacuum switched off for tables (F65)

    func testTablesWithAutovacuumOffAreNamed() {
        XCTAssertTrue(texts(PGRisks(autovacuumOff: [])).isEmpty); XCTAssertTrue(texts(PGRisks(autovacuumOff: nil)).isEmpty, "not checked is not a finding")
        let one = PostgresRisks.assess(PGRisks(autovacuumOff: ["public.events"]))
        XCTAssertEqual(one.first?.severity, .warning); XCTAssertTrue(one[0].text.contains("switched off for table public.events:"), one[0].text)
        let many = texts(PGRisks(autovacuumOff: ["a.t1", "a.t2", "a.t3", "a.t4", "a.t5"]))
        XCTAssertTrue(many[0].contains("5 tables a.t1, a.t2, a.t3 and 2 more"), many[0])
    }

    // MARK: integrity switched off (F72)

    func testDisabledTriggersAndUnvalidatedConstraintsAreNamed() {
        XCTAssertTrue(texts(PGRisks(disabledTriggers: [], notValid: [])).isEmpty); XCTAssertTrue(texts(PGRisks(disabledTriggers: nil, notValid: nil)).isEmpty, "not checked is not a finding")
        let t = PostgresRisks.assess(PGRisks(disabledTriggers: ["public.orders (trigger audit_t)"]))
        XCTAssertEqual(t.first?.severity, .warning); XCTAssertTrue(t[0].text.contains("A trigger is switched off: public.orders (trigger audit_t)"), t[0].text)
        XCTAssertFalse(t[0].text.contains("foreign key"), t[0].text)
        let fk = texts(PGRisks(disabledTriggers: ["public.orders (foreign key checks)"]))
        XCTAssertTrue(fk[0].contains("rows that break the key"), fk[0])
        let many = texts(PGRisks(disabledTriggers: ["a.t1 (trigger x)", "a.t2 (trigger x)", "a.t3 (trigger x)", "a.t4 (trigger x)"]))
        XCTAssertTrue(many[0].contains("4 triggers are switched off") && many[0].contains("and 1 more"), many[0])
        let nv = PostgresRisks.assess(PGRisks(notValid: ["public.orders.orders_cust_fk"]))
        XCTAssertEqual(nv.first?.severity, .warning); XCTAssertTrue(nv[0].text.contains("Constraint public.orders.orders_cust_fk was added NOT VALID"), nv[0].text)
        let nvMany = texts(PGRisks(notValid: ["a.t.c1", "a.t.c2", "a.t.c3", "a.t.c4", "a.t.c5"]))
        XCTAssertTrue(nvMany[0].contains("5 constraints a.t.c1, a.t.c2, a.t.c3 and 2 more were"), nvMany[0])
    }

    // MARK: checksum failures (F74)

    func testChecksumFailuresAreCriticalAndNamed() {
        XCTAssertTrue(texts(PGRisks(checksumFailures: [])).isEmpty); XCTAssertTrue(texts(PGRisks(checksumFailures: nil)).isEmpty, "not checked is not a finding")
        let one = PostgresRisks.assess(PGRisks(checksumFailures: [PGChecksumFailure(database: "shop", count: 1)]))
        XCTAssertEqual(one.first?.severity, .critical); XCTAssertTrue(one[0].text.hasPrefix("1 data page failed the checksum check"), one[0].text)
        let many = texts(PGRisks(checksumFailures: [PGChecksumFailure(database: "a", count: 2), PGChecksumFailure(database: "b", count: 150), PGChecksumFailure(database: "c", count: 1), PGChecksumFailure(database: "d", count: 1)]))
        XCTAssertTrue(many[0].contains("154 data pages") && many[0].contains("b (150), a (2), c (1) and 1 more"), many[0])
    }

    // MARK: unlogged tables (F75)

    func testUnloggedTablesAreAWarningThatSaysWhatIsAtStake() {
        XCTAssertTrue(texts(PGRisks(unlogged: [])).isEmpty); XCTAssertTrue(texts(PGRisks(unlogged: nil)).isEmpty, "not checked is not a finding")
        let one = PostgresRisks.assess(PGRisks(unlogged: ["public.cache"]))
        XCTAssertEqual(one.first?.severity, .warning); XCTAssertTrue(one[0].text.hasPrefix("Table public.cache is UNLOGGED") && one[0].text.contains("it comes back empty"), one[0].text)
        let many = texts(PGRisks(unlogged: ["a.t1", "a.t2", "a.t3", "a.t4"]))
        XCTAssertTrue(many[0].contains("4 tables a.t1, a.t2, a.t3 and 1 more are UNLOGGED") && many[0].contains("they come back empty"), many[0])
    }

    // MARK: connection limits of roles and databases (F76)

    func testAFullConnectionLimitIsCriticalAndANearOneAWarning() {
        XCTAssertTrue(texts(PGRisks(connectionLimits: [])).isEmpty); XCTAssertTrue(texts(PGRisks(connectionLimits: nil)).isEmpty, "not checked is not a finding")
        let full = PostgresRisks.assess(PGRisks(connectionLimits: [PGConnectionLimit(isRole: true, name: "app", limit: 20, used: 20)]))
        XCTAssertEqual(full.first?.severity, .critical); XCTAssertTrue(full[0].text.contains("reached for role app (20 of 20)"), full[0].text)
        let near = PostgresRisks.assess(PGRisks(connectionLimits: [PGConnectionLimit(isRole: false, name: "shop", limit: 10, used: 9)]))
        XCTAssertEqual(near.first?.severity, .warning); XCTAssertTrue(near[0].text.contains("database shop (9 of 10)"), near[0].text)
        let both = PostgresRisks.assess(PGRisks(connectionLimits: [PGConnectionLimit(isRole: true, name: "a", limit: 5, used: 9), PGConnectionLimit(isRole: true, name: "b", limit: 10, used: 9)]))
        XCTAssertEqual(both.map(\.severity), [.critical, .warning], "over the limit counts as reached")
    }

    // MARK: subscriptions (F82)

    func testSubscriptionProblemsJoinTheRisks() {
        XCTAssertTrue(texts(PGRisks(subscriptionIssues: nil)).isEmpty); XCTAssertTrue(texts(PGRisks(subscriptionIssues: [])).isEmpty)
        let bad = HealthIssue(severity: .critical, text: "Subscription s1 is enabled but no apply worker is running: the copy is not being updated.")
        let r = PostgresRisks.assess(PGRisks(oldestTransactionSeconds: 3700, subscriptionIssues: [bad]))
        XCTAssertEqual(r.first, bad, "critical first")
        XCTAssertEqual(r.count, 2)
    }

    // MARK: synchronous standby missing (F81)

    func testAMissingSynchronousStandbyIsCriticalAndNamesTheSettings() {
        XCTAssertTrue(texts(PGRisks(syncStandbyMissing: nil)).isEmpty)
        let c = PostgresRisks.assess(PGRisks(syncStandbyMissing: PGSyncStandby(names: "ANY 1 (a, b)", synchronousCommit: "on")))
        XCTAssertEqual(c.first?.severity, .critical)
        XCTAssertTrue(c[0].text.contains("synchronous_standby_names = 'ANY 1 (a, b)', synchronous_commit = on") && c[0].text.contains("writes hang"), c[0].text)
    }

    // MARK: out-of-support versions (F80)

    func testAMajorVersionPastItsSupportDateIsReportedAndOnlyThen() {
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date { DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(identifier: "UTC"), year: y, month: m, day: d, hour: 12).date! }
        func issues(_ v: Int?, _ now: Date) -> [HealthIssue] { PostgresRisks.assess(PGRisks(serverVersionNum: v), now: now) }
        XCTAssertTrue(issues(nil, day(2031, 1, 1)).isEmpty, "not checked is not a finding")
        XCTAssertTrue(issues(140_012, day(2026, 11, 12)).isEmpty, "on the last day it is still supported")
        let just = issues(140_012, day(2026, 12, 20))
        XCTAssertEqual(just.first?.severity, .warning); XCTAssertTrue(just[0].text.hasPrefix("PostgreSQL 14 is out of support (the last fixes came 1 month ago)"), just[0].text)
        XCTAssertEqual(issues(140_012, day(2027, 6, 1)).first?.severity, .warning, "seven months past: a warning")
        XCTAssertEqual(issues(130_001, day(2026, 12, 4)).first?.severity, .critical, "13 ended a year ago: critical")
        XCTAssertEqual(issues(120_005, day(2026, 12, 4)).first?.severity, .critical, "12 ended two years ago")
        XCTAssertTrue(issues(150_003, day(2026, 12, 4)).isEmpty); XCTAssertTrue(issues(170_001, day(2026, 12, 4)).isEmpty)
        XCTAssertTrue(issues(180_000, day(2040, 1, 1)).count == 1, "18 ends in 2030")
        XCTAssertTrue(issues(190_000, day(2040, 1, 1)).isEmpty, "a version with no known date is never flagged")
        XCTAssertEqual(issues(90_624, day(2026, 12, 4)).first?.severity, .critical, "9.x")
    }

    // MARK: dead rows far behind (F79)

    func testTablesFarBehindOnVacuumAreNamedWithTheWorstFirst() {
        func b(_ n: String, dead: Int64, threshold: Double = 10_000, last: Date? = nil) -> AutovacuumBehind {
            AutovacuumBehind(schema: "public", table: n, deadTuples: dead, liveEstimate: 0, threshold: threshold, lastAutovacuum: last, lastVacuum: nil, autovacuumDisabled: false)
        }
        XCTAssertTrue(texts(PGRisks(deadRowsBehind: [])).isEmpty); XCTAssertTrue(texts(PGRisks(deadRowsBehind: nil)).isEmpty, "not checked is not a finding")
        let one = PostgresRisks.assess(PGRisks(deadRowsBehind: [b("events", dead: 800_000)]))
        XCTAssertEqual(one.first?.severity, .warning); XCTAssertTrue(one[0].text.hasPrefix("public.events has") && one[0].text.contains("80 times") && one[0].text.contains("never autovacuumed"), one[0].text)
        let two = texts(PGRisks(deadRowsBehind: [b("a", dead: 200_000), b("b", dead: 900_000)]))
        XCTAssertTrue(two[0].hasPrefix("public.b has") && two[0].contains("and 1 more table:"), two[0])
    }

    // MARK: open transactions (F78)

    func testALongOpenTransactionIsAWarningAfterAnHourAndCriticalAfterSix() {
        XCTAssertTrue(texts(PGRisks(oldestTransactionSeconds: nil)).isEmpty); XCTAssertTrue(texts(PGRisks(oldestTransactionSeconds: 3599)).isEmpty)
        let w = PostgresRisks.assess(PGRisks(oldestTransactionSeconds: 3600))
        XCTAssertEqual(w.first?.severity, .warning); XCTAssertTrue(w[0].text.hasPrefix("A client transaction has been open for"), w[0].text)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(oldestTransactionSeconds: 6 * 3600)).first?.severity, .critical)
    }

    // MARK: multixact age (F77)

    func testMultixactAgeUsesTheTransactionIDLimits() {
        XCTAssertTrue(texts(PGRisks(oldestMultixactAge: nil)).isEmpty); XCTAssertTrue(texts(PGRisks(oldestMultixactAge: 999_999_999)).isEmpty, "just under the warning limit")
        let w = PostgresRisks.assess(PGRisks(oldestMultixactAge: 1_000_000_000))
        XCTAssertEqual(w.first?.severity, .warning); XCTAssertTrue(w[0].text.hasPrefix("Multixact IDs are 1000 million old"), w[0].text)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(oldestMultixactAge: 1_500_000_000)).first?.severity, .critical)
        var l = AlertLimits.standard; l.xidWarnMillions = 200; l.xidCriticalMillions = 300
        XCTAssertEqual(PostgresRisks.assess(PGRisks(oldestMultixactAge: 250_000_000), l).first?.severity, .warning, "the database's own limits")
    }

    // MARK: prepared transactions (F62)

    func testAPreparedTransactionIsReportedAfterAnHourAndCriticalAfterADay() {
        XCTAssertTrue(texts(PGRisks(oldestPreparedSeconds: 1800, preparedCount: 1)).isEmpty, "half an hour is a normal two-phase commit")
        XCTAssertEqual(PostgresRisks.assess(PGRisks(oldestPreparedSeconds: 7200, preparedCount: 1)).first?.severity, .warning)
        let c = PostgresRisks.assess(PGRisks(oldestPreparedSeconds: 90_000, preparedCount: 3))
        XCTAssertEqual(c.first?.severity, .critical); XCTAssertTrue(c[0].text.contains("3 prepared transactions in all") && c[0].text.contains("nothing finishes it by itself"), c[0].text)
        XCTAssertTrue(texts(PGRisks(oldestPreparedSeconds: nil, preparedCount: 0)).isEmpty, "none, or not checked: nothing to say")
    }

    // MARK: invalid indexes

    func testInvalidIndexIsAWarningThatNamesIt() {
        let r = PGRisks(invalidIndexes: [PGInvalidIndex(schema: "public", table: "orders", index: "orders_ref_idx"), PGInvalidIndex(schema: "public", table: "t", index: "t_idx")])
        let out = PostgresRisks.assess(r)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].severity, .warning)
        XCTAssertTrue(out[0].text.contains("public.orders_ref_idx on orders and 1 more"), out[0].text)
        XCTAssertTrue(out[0].text.contains("CREATE INDEX CONCURRENTLY"))
    }

    // MARK: sequences

    func testSequenceThresholdsAreInclusiveOfTheLimit() {
        XCTAssertTrue(texts(PGRisks(sequences: [seq(84.9)])).isEmpty)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(sequences: [seq(85)])).first?.severity, .warning)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(sequences: [seq(94.9)])).first?.severity, .warning)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(sequences: [seq(95)])).first?.severity, .critical)
    }

    func testSequenceNamesTheFullestAndCountsTheOthers() {
        let out = texts(PGRisks(sequences: [seq(86, "a_seq"), seq(99, "b_seq"), seq(90, "c_seq"), seq(10, "d_seq")]))
        XCTAssertEqual(out.count, 1)
        XCTAssertTrue(out[0].contains("public.b_seq (integer) is 99 % used"), out[0])
        XCTAssertTrue(out[0].contains("2 more are close"), out[0])
    }

    func testSequenceUsesTheDatabasesOwnLimits() {
        var l = AlertLimits(); l.sequenceWarn = 70; l.sequenceCritical = 80
        XCTAssertEqual(PostgresRisks.assess(PGRisks(sequences: [seq(75)]), l).first?.severity, .warning)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(sequences: [seq(80)]), l).first?.severity, .critical)
        XCTAssertTrue(texts(PGRisks(sequences: [seq(75)])).isEmpty, "the standard limit would not have said anything")
    }

    // MARK: slots

    private let gib: Int64 = 1_073_741_824

    func testSlotKeepingWALBack() {
        let quiet = PGRisks(slots: [PGSlotUse(name: "old_consumer", active: false, retainedBytes: gib / 2, walStatus: "extended")])
        XCTAssertTrue(PostgresRisks.assess(quiet).isEmpty, "under 1 GiB is not a finding")
        let warn = PostgresRisks.assess(PGRisks(slots: [PGSlotUse(name: "old_consumer", active: false, retainedBytes: 3 * gib, walStatus: "extended")]))
        XCTAssertEqual(warn.first?.severity, .warning)
        XCTAssertTrue(warn[0].text.contains("old_consumer"), warn[0].text)
        XCTAssertTrue(warn[0].text.contains("nobody is reading it"), warn[0].text)
        let crit = PostgresRisks.assess(PGRisks(slots: [PGSlotUse(name: "s", active: true, retainedBytes: 12 * gib, walStatus: "reserved")]))
        XCTAssertEqual(crit.first?.severity, .critical)
        XCTAssertTrue(crit[0].text.contains("a slow reader"), crit[0].text)
    }

    func testLostSlotIsCritical() {
        let out = PostgresRisks.assess(PGRisks(slots: [PGSlotUse(name: "gone", active: false, retainedBytes: nil, walStatus: "lost")]))
        XCTAssertEqual(out.first?.severity, .critical)
        XCTAssertTrue(out[0].text.contains("lost WAL"))
    }

    // MARK: lag

    func testLagWarnsAndEscalates() {
        XCTAssertTrue(texts(PGRisks(replicaLagSeconds: 59)).isEmpty)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(replicaLagSeconds: 60)).first?.severity, .warning)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(replicaLagSeconds: 600)).first?.severity, .critical)
        XCTAssertTrue(texts(PGRisks(replicaLagSeconds: 90))[0].hasPrefix("A standby is "))
        XCTAssertTrue(texts(PGRisks(replicaLagSeconds: 90, isStandby: true))[0].hasPrefix("This standby is "))
    }

    func testLagUsesTheDatabasesOwnLimits() {
        var l = AlertLimits(); l.lagWarnSeconds = 300; l.lagCriticalSeconds = 1800
        XCTAssertTrue(texts(PGRisks(replicaLagSeconds: 200), l).isEmpty, "a standby allowed to be minutes behind is not a problem")
        XCTAssertEqual(PostgresRisks.assess(PGRisks(replicaLagSeconds: 400), l).first?.severity, .warning)
    }

    func testWorstFirst() {
        let r = PGRisks(invalidIndexes: [PGInvalidIndex(schema: "public", table: "t", index: "i")], sequences: [seq(99)])
        XCTAssertEqual(PostgresRisks.assess(r).map(\.severity), [.critical, .warning])
    }

    // MARK: F28 the limits

    func testStandardLimitsAreWhatTheAppAlwaysUsed() {
        let t = AlertLimits.standard.postgres, o = PostgresHealth.Thresholds()
        XCTAssertEqual(t.connectionsWarn, o.connectionsWarn)
        XCTAssertEqual(t.connectionsCritical, o.connectionsCritical)
        XCTAssertEqual(t.idleInTransactionWarn, o.idleInTransactionWarn)
        XCTAssertEqual(t.idleInTransactionCritical, o.idleInTransactionCritical)
        XCTAssertEqual(t.blockedWarn, o.blockedWarn)
        XCTAssertEqual(t.blockedCritical, o.blockedCritical)
        XCTAssertEqual(t.xidWarn, o.xidWarn)
        XCTAssertEqual(t.xidCritical, o.xidCritical)
    }

    func testClampingKeepsEveryLimitRealAndOrdered() {
        var l = AlertLimits()
        l.connectionsWarn = 0; l.connectionsCritical = -5
        l.idleTxWarnMinutes = 99_999; l.idleTxCriticalMinutes = 1
        l.xidWarnMillions = 5; l.xidCriticalMillions = 9_999
        l.sequenceWarn = 10
        let c = l.clamped
        XCTAssertEqual(c.connectionsWarn, 1); XCTAssertEqual(c.connectionsCritical, 1)
        XCTAssertEqual(c.idleTxWarnMinutes, 1440); XCTAssertEqual(c.idleTxCriticalMinutes, 1440, "critical is never below warning")
        XCTAssertEqual(c.xidWarnMillions, 100); XCTAssertEqual(c.xidCriticalMillions, 2000)
        XCTAssertEqual(c.sequenceWarn, 50)
        XCTAssertEqual(c.clamped, c, "clamping twice changes nothing")
    }

    func testCustomLimitsChangeTheJudgement() {
        let q = PostgresQuick(connections: 85, maxConnections: 100, idleInTransactionSeconds: nil, blockedCount: 0, longestBlockedSeconds: nil, oldestXidAge: nil,
                              archiverFailures: 0, lastFailure: nil, lastArchived: nil, inRecovery: false)
        XCTAssertEqual(PostgresHealth.assess(q, AlertLimits.standard.postgres).first?.severity, .warning)
        var relaxed = AlertLimits(); relaxed.connectionsWarn = 95; relaxed.connectionsCritical = 99
        XCTAssertTrue(PostgresHealth.assess(q, relaxed.postgres).isEmpty, "a database meant to run at 85 % is not orange")
        var strict = AlertLimits(); strict.connectionsWarn = 50; strict.connectionsCritical = 80
        XCTAssertEqual(PostgresHealth.assess(q, strict.postgres).first?.severity, .critical)
    }

    func testOldSavedDatabasesLoadWithTheStandardLimits() throws {
        let old = """
        {"id":"\(UUID().uuidString)","name":"Old","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}
        """
        let db = try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8))
        XCTAssertTrue(db.limits.isStandard)
    }

    func testLimitsSurviveASaveAndLoadAndGarbageIsTidied() throws {
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"
        db.limits.connectionsWarn = 92; db.limits.connectionsCritical = 97; db.limits.lagWarnSeconds = 300; db.limits.lagCriticalSeconds = 900
        let back = try JSONDecoder().decode(DirectDatabase.self, from: JSONEncoder().encode(db))
        XCTAssertEqual(back.limits, db.limits)
        let evil = #"{"connectionsWarn":-3,"connectionsCritical":10000,"lagWarnSeconds":0,"sequenceWarn":"x"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(AlertLimits.self, from: Data(evil.utf8)), "a wrong type is refused rather than guessed")
        let hostile = #"{"connectionsWarn":-3,"connectionsCritical":10000,"lagWarnSeconds":0}"#
        let l = try JSONDecoder().decode(AlertLimits.self, from: Data(hostile.utf8))
        XCTAssertEqual(l.connectionsWarn, 1); XCTAssertEqual(l.connectionsCritical, 100); XCTAssertEqual(l.lagWarnSeconds, 1)
        XCTAssertEqual(l.xidWarnMillions, 1000, "a missing key is the standard value")
    }
}
