import XCTest
@testable import MobileDBA

final class TableDetailTests: XCTestCase {
    private func detail(kind: String = "table", rows: Int64? = 50_000, xid: Int64? = 1000, cols: [PGColumn]? = [], idx: [PGTableIndex]? = [], cons: [PGConstraint]? = [PGConstraint(name: "t_pkey", kind: "primary key", definition: "PRIMARY KEY (id)")], use: PGTableUse? = PGTableUse()) -> PGTableDetail {
        PGTableDetail(schema: "public", name: "t", kind: kind, owner: "app", estimatedRows: rows, heapBytes: 100, indexBytes: 50, toastBytes: 0, totalBytes: 150, xidAge: xid,
                      options: [], partitionOf: nil, columns: cols, indexes: idx, constraints: cons, use: use)
    }

    func testAHealthyTableHasNothingToLookAt() {
        XCTAssertTrue(TableDetailRules.findings(detail()).isEmpty)
    }
    func testNoPrimaryKeyIsReportedOnlyForPlainTablesAndOnlyWhenKnown() {
        XCTAssertEqual(TableDetailRules.findings(detail(cons: [])).count, 1)
        XCTAssertTrue(TableDetailRules.findings(detail(kind: "materialized view", cons: [])).isEmpty)
        XCTAssertTrue(TableDetailRules.findings(detail(cons: nil)).isEmpty, "could not be read is not the same as none")
    }
    func testInvalidIndex() {
        let bad = PGTableIndex(name: "ix", definition: "CREATE INDEX ix", bytes: 1, scans: 0, primary: false, unique: false, valid: false)
        XCTAssertTrue(TableDetailRules.findings(detail(idx: [bad])).first!.text.contains("Invalid index ix"))
    }
    func testDeadRowsNeedEnoughOfThemAndASharp() {
        var u = PGTableUse(); u.live = 9_000; u.dead = 1_000
        XCTAssertEqual(TableDetailRules.findings(detail(use: u)).first?.severity, .warning)
        u.live = 5_000; u.dead = 5_000
        XCTAssertEqual(TableDetailRules.findings(detail(use: u)).first?.severity, .critical)
        u.live = 100; u.dead = 50
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).isEmpty, "50 dead rows are nothing")
        u.live = 99_000; u.dead = 1_000
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).isEmpty, "1 % is nothing")
    }
    func testSequentialScansOfABigTable() {
        var u = PGTableUse(); u.seqScans = 500; u.idxScans = 10
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).first!.text.contains("sequential scans"))
        XCTAssertTrue(TableDetailRules.findings(detail(rows: 500, use: u)).isEmpty, "a small table is fine to scan")
        u.seqScans = 50
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).isEmpty, "too few scans to say")
    }
    func testStaleStatistics() {
        var u = PGTableUse(); u.modsSinceAnalyze = 200_000; u.lastAnalyze = Date().addingTimeInterval(-3 * 86_400)
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).first!.text.contains("analyze"))
        u.lastAnalyze = Date().addingTimeInterval(-60)
        XCTAssertTrue(TableDetailRules.findings(detail(use: u)).isEmpty)
    }
    func testXidAge() {
        XCTAssertEqual(TableDetailRules.findings(detail(xid: 1_100_000_000)).first?.severity, .warning)
        XCTAssertEqual(TableDetailRules.findings(detail(xid: 1_600_000_000)).first?.severity, .critical)
        XCTAssertTrue(TableDetailRules.findings(detail(xid: 900_000_000)).isEmpty)
    }
    func testWorstComesFirst() {
        var u = PGTableUse(); u.live = 100; u.dead = 90_000
        let f = TableDetailRules.findings(detail(cons: [], use: u))
        XCTAssertEqual(f.map(\.severity), [.critical, .warning])
    }
    func testSharesAndKinds() {
        var u = PGTableUse(); u.updates = 200; u.hotUpdates = 50; u.seqScans = 1; u.idxScans = 3
        XCTAssertEqual(u.hotShare, 0.25); XCTAssertEqual(u.seqShare, 0.25)
        XCTAssertNil(PGTableUse().hotShare)
        XCTAssertEqual(PGConstraint.kindName("f"), "foreign key"); XCTAssertEqual(PGConstraint.kindName("zz"), "zz")
    }
    func testTheShareTextHasTheParts() {
        let c = [PGColumn(position: 1, name: "id", type: "integer", notNull: true, defaultExpr: "nextval('s'::regclass)")]
        let t = TableDetailRules.text(detail(cols: c))
        XCTAssertTrue(t.contains("public.t (table), owner app")); XCTAssertTrue(t.contains("id integer NOT NULL DEFAULT nextval"))
        XCTAssertTrue(t.contains("t_pkey: PRIMARY KEY (id)"))
    }
    func testRegclassLiteralQuotesBothParts() {
        XCTAssertEqual(PostgresDirect.regclassLiteral(schema: "My\"S", table: "o'brien"), "'\"My\"\"S\".\"o''brien\"'")
    }
}
