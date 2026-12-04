import XCTest
import PostgresNIO
@testable import MobileDBA

/// F51: the rules (pure) and a real publisher and subscriber (TEST_RUNNER_HOLD_LOGICAL=1, LOGICAL_PUB_PORT with wal_level = logical, LOGICAL_SUB_PORT; trust).
final class LogicalReplicationTests: XCTestCase {
    func testThePasswordNeverStaysInAConnectionString() {
        XCTAssertEqual(LogicalRules.hidePassword("host=db1 port=5432 user=repl password=secret dbname=shop"), "host=db1 port=5432 user=repl dbname=shop")
        XCTAssertEqual(LogicalRules.hidePassword("host=db1 password='p w\\'d' user=repl"), "host=db1 user=repl")
        XCTAssertEqual(LogicalRules.hidePassword("password = abc host=h"), "host=h")
        XCTAssertEqual(LogicalRules.hidePassword("host=h sslpassword=x passfile=/a/b dbname='my db'"), "host=h dbname='my db'")
        XCTAssertEqual(LogicalRules.hidePassword("PASSWORD=Secret1 host=h"), "host=h")
        for s in ["host=h password=hunter2", "password='hunter2' host=h", "host=h password = 'hun ter2'"] { XCTAssertFalse(LogicalRules.hidePassword(s).contains("hunter2"), s) }
    }

    private func sub(_ name: String = "s1", enabled: Bool = true, total: Int = 2, ready: Int = 2, worker: Bool = true, age: Double? = 5, apply: Int64? = 0, sync: Int64? = 0) -> PGSubscription {
        PGSubscription(name: name, enabled: enabled, publications: ["p"], slot: name, connection: nil, tablesTotal: total, tablesReady: ready, workerRunning: worker, receiptAgeSeconds: age, applyErrors: apply, syncErrors: sync)
    }
    private func report(_ subs: [PGSubscription] = [], slots: [PGLogicalSlot] = []) -> LogicalReport { LogicalReport(publications: [], subscriptions: subs, slots: slots, isStandby: false) }
    private func texts(_ r: LogicalReport) -> [HealthIssue] { LogicalRules.findings(r) }

    func testAHealthySubscriptionHasNothingToReport() { XCTAssertTrue(texts(report([sub()])).isEmpty) }
    func testDisabledAndWorkerlessAndErrorsAndSyncing() {
        XCTAssertEqual(texts(report([sub(enabled: false)])).map(\.severity), [.warning])
        let noWorker = texts(report([sub(worker: false)]))
        XCTAssertEqual(noWorker.first?.severity, .critical); XCTAssertTrue(noWorker[0].text.contains("no apply worker"))
        XCTAssertEqual(texts(report([sub(apply: 3)])).first?.severity, .critical)
        XCTAssertTrue(texts(report([sub(apply: 1)]))[0].text.contains("1 time while"))
        XCTAssertEqual(texts(report([sub(sync: 1)])).first?.severity, .critical)
        let syncing = texts(report([sub(total: 5, ready: 3)]))
        XCTAssertEqual(syncing.first?.severity, .warning); XCTAssertTrue(syncing[0].text.contains("2 of 5 tables are not ready"))
        XCTAssertTrue(texts(report([sub(apply: nil, sync: nil)])).isEmpty, "PostgreSQL 14 has no error counters: not an error")
    }
    func testSilenceFromThePublisherUsesTheLagLimits() {
        XCTAssertTrue(texts(report([sub(age: 30)])).isEmpty)
        XCTAssertEqual(texts(report([sub(age: 120)])).first?.severity, .warning)
        XCTAssertEqual(texts(report([sub(age: 900)])).first?.severity, .critical)
        var l = AlertLimits(); l.lagWarnSeconds = 600; l.lagCriticalSeconds = 1200
        XCTAssertTrue(LogicalRules.findings(report([sub(age: 120)]), limits: l).isEmpty)
    }
    func testSlotsByRetainedWalAndLost() {
        func slot(_ b: Int64?, active: Bool = false, status: String? = "reserved") -> PGLogicalSlot { PGLogicalSlot(name: "ls", plugin: "pgoutput", active: active, retainedBytes: b, flushLagBytes: nil, walStatus: status) }
        XCTAssertTrue(texts(report(slots: [slot(100 << 20)])).isEmpty)
        let inactive = texts(report(slots: [slot(2 << 30)]))
        XCTAssertEqual(inactive.first?.severity, .warning); XCTAssertTrue(inactive[0].text.contains("nobody is reading it"))
        XCTAssertEqual(texts(report(slots: [slot(20 << 30, active: true)])).first?.severity, .critical)
        XCTAssertTrue(texts(report(slots: [slot(20 << 30, active: true)]))[0].text.contains("connected but behind"))
        XCTAssertTrue(texts(report(slots: [slot(nil, status: "lost")]))[0].text.contains("lost WAL"))
        XCTAssertTrue(texts(report(slots: [slot(nil)])).isEmpty, "a standby does not measure it")
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment
    private func db(_ key: String, _ name: String) throws -> DirectDatabase {
        guard env["HOLD_LOGICAL"] != nil, let port = env[key].flatMap(Int.init) else { throw XCTSkip("HOLD_LOGICAL / \(key) not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = name
        return d
    }
    private func exec(_ d: DirectDatabase, _ sql: String) async throws { try await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private func scalar(_ d: DirectDatabase, _ sql: String) async throws -> String? {
        try await PostgresDirect.withConnection(d, password: "x") { c in try await PostgresDirect.rows(c, "SELECT (\(sql))::text AS v").first.flatMap { try? $0["v"].decode(String?.self) } ?? nil }
    }

    /// Awaited, so nothing is left behind for the next test (a subscription that stays makes every later report show it).
    private func cleanUp() async {
        guard env["HOLD_LOGICAL"] != nil, let pub = try? db("LOGICAL_PUB_PORT", "pub"), let sub = try? db("LOGICAL_SUB_PORT", "sub") else { return }
        try? await exec(sub, "ALTER SUBSCRIPTION lg_sub DISABLE"); try? await exec(sub, "ALTER SUBSCRIPTION lg_sub SET (slot_name = NONE)"); try? await exec(sub, "DROP SUBSCRIPTION IF EXISTS lg_sub")
        try? await exec(pub, "SELECT pg_drop_replication_slot('lg_sub')"); try? await exec(pub, "DROP PUBLICATION IF EXISTS lg_pub")
        for t in ["lg_a", "lg_b"] { try? await exec(pub, "DROP TABLE IF EXISTS \(t)"); try? await exec(sub, "DROP TABLE IF EXISTS \(t)") }
    }
    override func tearDown() async throws { await cleanUp() }

    func testARealPublisherAndSubscriberAreReadAndAStoppedSubscriptionIsFlagged() async throws {
        let pub = try db("LOGICAL_PUB_PORT", "pub"), sub = try db("LOGICAL_SUB_PORT", "sub")
        try? await exec(sub, "ALTER SUBSCRIPTION lg_sub DISABLE"); try? await exec(sub, "ALTER SUBSCRIPTION lg_sub SET (slot_name = NONE)"); try? await exec(sub, "DROP SUBSCRIPTION IF EXISTS lg_sub")
        try? await exec(pub, "SELECT pg_drop_replication_slot('lg_sub')")
        try await exec(pub, "DROP PUBLICATION IF EXISTS lg_pub"); for t in ["lg_a", "lg_b"] { try await exec(pub, "DROP TABLE IF EXISTS \(t)"); try await exec(sub, "DROP TABLE IF EXISTS \(t)") }
        for t in ["lg_a", "lg_b"] { try await exec(pub, "CREATE TABLE \(t) (id int PRIMARY KEY, v text)"); try await exec(sub, "CREATE TABLE \(t) (id int PRIMARY KEY, v text)")
            try await exec(pub, "INSERT INTO \(t) SELECT g, md5(g::text) FROM generate_series(1, 1000) g") }
        try await exec(pub, "CREATE PUBLICATION lg_pub FOR TABLE lg_a, lg_b")
        let port = try XCTUnwrap(env["LOGICAL_PUB_PORT"])
        try await exec(sub, "CREATE SUBSCRIPTION lg_sub CONNECTION 'host=127.0.0.1 port=\(port) user=postgres password=topsecret dbname=postgres' PUBLICATION lg_pub")
        // wait until both tables are ready on the subscriber
        var s: PGSubscription?
        for _ in 0 ..< 40 {
            let r = try await DirectBackend(db: sub, password: "x").logicalReport()
            s = r.subscriptions.first { $0.name == "lg_sub" }
            if s?.tablesReady == 2, s?.workerRunning == true { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let got = try XCTUnwrap(s)
        XCTAssertEqual(got.tablesTotal, 2); XCTAssertEqual(got.tablesReady, 2); XCTAssertTrue(got.workerRunning); XCTAssertTrue(got.enabled)
        XCTAssertEqual(got.publications, ["lg_pub"]); XCTAssertEqual(got.slot, "lg_sub")
        XCTAssertNotNil(got.connection); XCTAssertFalse(got.connection!.contains("topsecret"), got.connection!); XCTAssertTrue(got.connection!.contains("host=127.0.0.1"))
        let healthy = LogicalRules.findings(LogicalReport(publications: [], subscriptions: [got], slots: [], isStandby: false))
        XCTAssertTrue(healthy.isEmpty, healthy.map(\.text).joined(separator: "\n"))
        // F82: the same healthy subscription is nothing in Risks (a subscription exists, so it was really judged)
        let riskHealthy = try await PostgresRisks.report(sub, password: "x")
        XCTAssertEqual(riskHealthy.risks.subscriptionIssues, [], riskHealthy.risks.subscriptionIssues?.map(\.text).joined(separator: "\n") ?? "nil")

        let p = try await DirectBackend(db: pub, password: "x").logicalReport()
        let mine = try XCTUnwrap(p.publications.first { $0.name == "lg_pub" }); XCTAssertEqual(mine.tables, 2); XCTAssertEqual(mine.events, "insert, update, delete, truncate")
        let slot = try XCTUnwrap(p.slots.first { $0.name == "lg_sub" })
        XCTAssertTrue(slot.active); XCTAssertEqual(slot.plugin, "pgoutput"); XCTAssertNotNil(slot.retainedBytes)
        XCTAssertTrue(p.subscriptions.isEmpty)

        // data really flows
        try await exec(pub, "INSERT INTO lg_a VALUES (5000, 'x')")
        var rows = "0"
        for _ in 0 ..< 20 { rows = try await scalar(sub, "SELECT count(*) FROM lg_a WHERE id = 5000") ?? "0"; if rows == "1" { break }; try await Task.sleep(nanoseconds: 300_000_000) }
        XCTAssertEqual(rows, "1")

        // stop it: flagged, and the slot on the publisher is no longer read
        try await exec(sub, "ALTER SUBSCRIPTION lg_sub DISABLE")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let off = try await DirectBackend(db: sub, password: "x").logicalReport()
        XCTAssertTrue(LogicalRules.findings(off).first?.text.contains("is disabled") ?? false)
        // F82: and it shows in Risks and in the status dot
        let riskOff = try await PostgresRisks.report(sub, password: "x")
        XCTAssertTrue(riskOff.issues.contains { $0.text.contains("Subscription lg_sub is disabled") }, riskOff.issues.map(\.text).joined(separator: "\n"))
        let dot = try await PostgresHealth.statusIssues(sub, password: "x", limits: .standard)
        XCTAssertTrue(dot.contains { $0.text.contains("Subscription lg_sub is disabled") })
        let pubRisks = try await PostgresRisks.report(pub, password: "x")
        XCTAssertEqual(pubRisks.risks.subscriptionIssues, [], "the publisher has no subscription: nothing to judge")
        let pOff = try await DirectBackend(db: pub, password: "x").logicalReport()
        XCTAssertFalse(try XCTUnwrap(pOff.slots.first { $0.name == "lg_sub" }).active)
    }
}
