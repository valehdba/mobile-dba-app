import XCTest
@testable import MobileDBA

/// F36: which statements are built and when they are refused, what "needs attention" means, and how a result is judged. Pure; the real server is in
/// MaintenanceIntegrationTests.
final class MaintenanceTests: XCTestCase {
    private func table(_ name: String = "orders", schema: String = "public", kind: String = "r", total: Int64 = 100 << 20, heap: Int64 = 60 << 20, idx: Int64 = 40 << 20, indexes: Int = 2,
                       files: [Int64] = [101, 102], live: Int64? = 9_000, dead: Int64? = 1_000, vac: Date? = nil, autovac: Date? = nil, ana: Date? = nil, autoana: Date? = nil,
                       mods: Int64? = 0, owner: String = "app", can: Bool = true) -> PGTableInfo {
        PGTableInfo(schema: schema, name: name, kind: kind, totalBytes: total, heapBytes: heap, indexBytes: idx, indexCount: indexes, indexFiles: files, liveTuples: live, deadTuples: dead,
                    lastVacuum: vac, lastAutovacuum: autovac, lastAnalyze: ana, lastAutoanalyze: autoana, modsSinceAnalyze: mods, owner: owner, canMaintain: can)
    }
    private func plan(_ a: MaintenanceAction, _ t: PGTableInfo?) -> MaintenancePlan? { if case let .success(p) = Maintenance.plan(a, table: t) { return p }; return nil }
    private func refusal(_ a: MaintenanceAction, _ t: PGTableInfo?) -> String? { if case let .failure(.why(w)) = Maintenance.plan(a, table: t) { return w }; return nil }

    // MARK: the statements

    func testEachActionIsOneExactQuotedStatement() throws {
        let t = table()
        XCTAssertEqual(try XCTUnwrap(plan(.vacuum, t)).statement, "VACUUM \"public\".\"orders\"")
        XCTAssertEqual(try XCTUnwrap(plan(.vacuumAnalyze, t)).statement, "VACUUM (ANALYZE) \"public\".\"orders\"")
        XCTAssertEqual(try XCTUnwrap(plan(.analyze, t)).statement, "ANALYZE \"public\".\"orders\"")
        XCTAssertEqual(try XCTUnwrap(plan(.reindex, t)).statement, "REINDEX TABLE CONCURRENTLY \"public\".\"orders\"")
        XCTAssertEqual(try XCTUnwrap(plan(.vacuum, t)).confirmWord, "orders")
        XCTAssertEqual(try XCTUnwrap(plan(.vacuum, t)).title, "VACUUM public.orders")
    }

    func testAnAwkwardNameStaysInsideItsQuotes() throws {
        let t = table("we\"ird'; DROP TABLE x;--", schema: "my \"schema\"")
        XCTAssertEqual(try XCTUnwrap(plan(.vacuum, t)).statement, "VACUUM \"my \"\"schema\"\"\".\"we\"\"ird'; DROP TABLE x;--\"")
    }

    func testNothingElseIsOffered() {
        XCTAssertEqual(MaintenanceAction.allCases.count, 4)
        for a in MaintenanceAction.allCases {
            let s = a.statement(table())
            XCTAssertFalse(s.uppercased().contains("FULL"), "VACUUM FULL locks the table against reads and writes")
            XCTAssertFalse(s.uppercased().contains("CLUSTER") || s.uppercased().contains("DATABASE") || s.uppercased().contains("SYSTEM"))
            XCTAssertFalse(s.contains(";"), "one statement")
            if s.hasPrefix("REINDEX") { XCTAssertTrue(s.contains("CONCURRENTLY"), "never a REINDEX that blocks writes") }
        }
    }

    // MARK: refusals

    func testWhenItIsRefusedAndWhy() {
        XCTAssertNotNil(refusal(.vacuum, nil), "a table that is not there")
        XCTAssertTrue(refusal(.vacuum, table(kind: "p"))?.contains("partitions") == true)
        XCTAssertTrue(refusal(.vacuum, table(kind: "v")) != nil)
        let notMine = refusal(.vacuum, table(owner: "other", can: false))
        XCTAssertTrue(notMine?.contains("belongs to other") == true && notMine?.contains("do nothing") == true, notMine ?? "nil")
        XCTAssertTrue(refusal(.reindex, table(indexes: 0, files: []))?.contains("no indexes") == true)
        XCTAssertNotNil(plan(.vacuum, table(indexes: 0, files: [])), "a table without indexes can still be vacuumed")
        XCTAssertNotNil(plan(.vacuum, table(kind: "m")), "a materialized view can be maintained")
        XCTAssertEqual(Maintenance.checkProblem(nil, action: .vacuum), refusal(.vacuum, nil))
        XCTAssertNil(Maintenance.checkProblem(table(), action: .analyze))
    }

    func testWarningsSayWhatToExpect() throws {
        let re = try XCTUnwrap(plan(.reindex, table(idx: 5 << 30))).warnings
        XCTAssertTrue(re.contains { $0.contains("5.0 GiB of free disk space") }, re.joined(separator: "\n"))
        XCTAssertTrue(re.contains { $0.contains("invalid index") && $0.contains("Risks") })
        XCTAssertTrue(re.contains { $0.contains("open now") })
        XCTAssertTrue(try XCTUnwrap(plan(.vacuum, table(heap: 40 << 30))).warnings.contains { $0.contains("can take a long time") })
        XCTAssertTrue(try XCTUnwrap(plan(.vacuum, table())).warnings.isEmpty)
        XCTAssertTrue(try XCTUnwrap(plan(.analyze, table(heap: 40 << 30))).warnings.isEmpty, "analyze samples: size does not matter")
        XCTAssertTrue(try XCTUnwrap(plan(.vacuum, table(kind: "m"))).warnings.contains { $0.contains("materialized view") })
    }

    // MARK: what needs attention

    func testWhatNeedsAVacuumOrAnAnalyze() {
        XCTAssertTrue(table(live: 9_000, dead: 1_000).needsVacuum, "1,000 dead rows and 10 %")
        XCTAssertFalse(table(live: 9_001, dead: 999).needsVacuum, "under 1,000 dead rows")
        XCTAssertFalse(table(live: 1_000_000, dead: 5_000).needsVacuum, "a big table with a small share")
        XCTAssertFalse(table(live: nil, dead: nil).needsVacuum)
        XCTAssertTrue(table(live: 10_000, mods: 1_000).needsAnalyze)
        XCTAssertFalse(table(live: 10_000, mods: 999).needsAnalyze)
        XCTAssertFalse(table(live: 1_000_000, mods: 50_000).needsAnalyze, "5 % is not a tenth")
        XCTAssertEqual(table(live: 9_000, dead: 1_000).deadFraction, 0.1, accuracy: 0.0001)
        let a = Date(timeIntervalSince1970: 1_000), b = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(table(vac: a, autovac: b).lastVacuumed, b, "a vacuum by autovacuum counts")
        XCTAssertEqual(table(ana: b, autoana: a).lastAnalyzed, b)
        XCTAssertNil(table().lastVacuumed)
    }

    // MARK: did it happen

    func testTheResultIsJudgedFromWhatTheTableSaysAfterwards() {
        let t0 = Date(timeIntervalSince1970: 1_000), t1 = Date(timeIntervalSince1970: 2_000)
        let before = table(vac: t0, ana: t0)
        XCTAssertTrue(Maintenance.verified(.vacuum, before: before, after: table(vac: t1, ana: t0)))
        XCTAssertFalse(Maintenance.verified(.vacuum, before: before, after: table(vac: t0, ana: t1)), "an analyze is not a vacuum")
        XCTAssertFalse(Maintenance.verified(.vacuum, before: before, after: before), "nothing changed: it did not happen")
        XCTAssertTrue(Maintenance.verified(.vacuum, before: table(), after: table(vac: t1)), "the first vacuum ever")
        XCTAssertTrue(Maintenance.verified(.analyze, before: before, after: table(vac: t0, ana: t1)))
        XCTAssertFalse(Maintenance.verified(.vacuumAnalyze, before: before, after: table(vac: t1, ana: t0)), "both must show")
        XCTAssertTrue(Maintenance.verified(.vacuumAnalyze, before: before, after: table(vac: t1, ana: t1)))
        XCTAssertTrue(Maintenance.verified(.reindex, before: table(files: [1, 2]), after: table(files: [7, 8])))
        XCTAssertFalse(Maintenance.verified(.reindex, before: table(files: [1, 2]), after: table(files: [7, 2])), "one index was not rebuilt")
        XCTAssertFalse(Maintenance.verified(.reindex, before: table(files: [1, 2]), after: table(files: [1, 2])))
        XCTAssertFalse(Maintenance.verified(.reindex, before: table(files: [1]), after: table(indexes: 0, files: [])))
    }

    func testTheSummary() {
        let before = table(heap: 100 << 20, idx: 50 << 20, dead: 4_000), after = table(heap: 90 << 20, idx: 30 << 20, dead: 0)
        XCTAssertEqual(Maintenance.summary(.vacuum, before: before, after: after, seconds: 2.34), "Took 2.3 s. Dead rows: \((4_000).formatted()) before, 0 now. Table file: 100.0 MiB before, 90.0 MiB now.")
        XCTAssertEqual(Maintenance.summary(.reindex, before: before, after: after, seconds: 1), "Took 1.0 s. Indexes: 50.0 MiB before, 30.0 MiB now.")
        XCTAssertEqual(Maintenance.summary(.analyze, before: before, after: after, seconds: 0.5), "Took 0.5 s.")
    }

    // MARK: the switch and the log

    func testTheSwitchIsOffByDefaultAndAFileCannotTurnItOn() throws {
        XCTAssertFalse(DirectDatabase().allowMaintenance)
        let old = #"{"id":"\#(UUID().uuidString)","name":"Old","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}"#
        XCTAssertFalse(try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8)).allowMaintenance)
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"; db.allowMaintenance = true
        let plan = try Transfer.plan(TransferPayload(includesSecrets: false, entries: [TransferPayload.Entry(database: db)]), existing: [])
        XCTAssertFalse(plan.toAdd[0].database.allowMaintenance, "an imported database never arrives with maintenance switched on")
        var oracle = db; oracle.kind = .oracle
        XCTAssertFalse(oracle.asTarget.allowMaintenance)
        XCTAssertTrue(db.asTarget.allowMaintenance)
    }

    func testTheChangeLogKnowsMaintenanceAndOldEntriesStillLoad() throws {
        XCTAssertEqual(ChangeEntry.Kind.maintenance.label, "Maintenance")
        XCTAssertTrue(ChangeEntry.Kind.allCases.contains(.maintenance))
        let old = #"{"id":"\#(UUID().uuidString)","time":1800000000,"databaseID":"\#(UUID().uuidString)","databaseName":"d","kind":"session","title":"t","sql":[],"outcome":"done"}"#
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try d.decode(ChangeEntry.self, from: Data(old.utf8)).kind, .session)
    }
}
