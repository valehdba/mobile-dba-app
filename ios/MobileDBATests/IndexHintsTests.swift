import XCTest
@testable import MobileDBA

/// F40: what counts as a duplicate, a covered and an unused index, and which tables look like they miss one. Pure; the real catalogs are in
/// IndexHintsIntegrationTests (PostgreSQL 15, 17 and 18).
final class IndexHintsTests: XCTestCase {
    private func idx(_ name: String, _ cols: [Int], table: String = "orders", am: String = "btree", classes: [String]? = nil, pred: String = "", exprs: String = "",
                     unique: Bool = false, primary: Bool = false, valid: Bool = true, backs: Bool = false, size: Int64 = 100 << 20, scans: Int64 = 0, opts: [String]? = nil) -> PGIndexInfo {
        PGIndexInfo(schema: "public", table: table, name: name, definition: "CREATE INDEX \(name) ON public.\(table) USING \(am) (\(cols.map(String.init).joined(separator: ", ")))",
                    accessMethod: am, columns: cols, opclasses: classes ?? cols.map { _ in "1978" }, collations: cols.map { _ in "0" }, options: opts ?? cols.map { _ in "0" },
                    predicate: pred, expressions: exprs, unique: unique, primary: primary, valid: valid, backsConstraint: backs, sizeBytes: size, scans: scans)
    }

    // MARK: duplicates

    func testTwoIndexesWithEverythingTheSameAreADuplicate() {
        let f = IndexHints.duplicates([idx("orders_a_idx", [2]), idx("orders_a_idx2", [2]), idx("orders_b_idx", [3])])
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f[0].kind, .duplicate)
        XCTAssertEqual(Set(f[0].indexes.map(\.name)), ["orders_a_idx", "orders_a_idx2"])
        XCTAssertTrue(f[0].title.contains("orders_a_idx2 duplicates orders_a_idx"), f[0].title)
        XCTAssertTrue(f[0].detail.contains("100.0 MiB back"), f[0].detail)
    }

    func testTheOneThatMustStayIsTheOneKept() {
        let f = IndexHints.duplicates([idx("a_plain", [2], unique: true), idx("a_constraint", [2], unique: true, backs: true)])
        XCTAssertEqual(f.count, 1)
        XCTAssertTrue(f[0].title.contains("a_plain duplicates a_constraint"), "the one behind a constraint stays: \(f[0].title)")
        XCTAssertEqual(IndexHints.duplicates([idx("z_pk", [1], unique: true, primary: true), idx("a_dup", [1], unique: true)]).first?.title.contains("a_dup duplicates z_pk"), true)
    }

    func testThingsThatLookAlikeButAreNotTheSameIndex() {
        let base = idx("base", [2])
        XCTAssertTrue(IndexHints.duplicates([base, idx("other_opclass", [2], classes: ["9999"])]).isEmpty, "a different operator class (text_pattern_ops)")
        XCTAssertTrue(IndexHints.duplicates([base, idx("partial", [2], pred: "(b > 0)")]).isEmpty, "a partial index")
        XCTAssertTrue(IndexHints.duplicates([base, idx("desc", [2], opts: ["3"])]).isEmpty, "another sort order")
        XCTAssertTrue(IndexHints.duplicates([base, idx("hash", [2], am: "hash")]).isEmpty, "another kind")
        XCTAssertTrue(IndexHints.duplicates([base, idx("other_table", [2], table: "customers")]).isEmpty, "another table")
        XCTAssertTrue(IndexHints.duplicates([base, idx("two_cols", [2, 3])]).isEmpty)
        XCTAssertTrue(IndexHints.duplicates([base, idx("unique_same", [2], unique: true)]).isEmpty, "a unique index is not the same as a plain one: it is the covered case")
        XCTAssertTrue(IndexHints.duplicates([base, idx("broken", [2], valid: false)]).isEmpty, "an invalid one is for the Risks screen")
        XCTAssertEqual(IndexHints.duplicates([idx("e1", [0], exprs: "lower(d)"), idx("e2", [0], exprs: "lower(d)"), idx("e3", [0], exprs: "upper(d)")]).count, 1, "the same expression twice")
    }

    // MARK: covered

    func testAShorterIndexIsCoveredByALongerOneThatStartsTheSame() {
        let f = IndexHints.covered([idx("a_idx", [2]), idx("a_b_idx", [2, 3])])
        XCTAssertEqual(f.map(\.title), ["a_idx is covered by a_b_idx"])
        XCTAssertEqual(f[0].indexes.map(\.name), ["a_idx", "a_b_idx"])
        XCTAssertTrue(f[0].detail.contains("100.0 MiB"))
    }

    func testTheShorterOneIsKeptWhenItMustBeOrDiffers() {
        XCTAssertTrue(IndexHints.covered([idx("a_uq", [2], unique: true), idx("a_b_idx", [2, 3])]).isEmpty, "a unique index enforces something the longer one does not")
        XCTAssertTrue(IndexHints.covered([idx("a_con", [2], backs: true), idx("a_b_idx", [2, 3])]).isEmpty)
        XCTAssertTrue(IndexHints.covered([idx("b_idx", [3]), idx("a_b_idx", [2, 3])]).isEmpty, "b is not the START of (a, b)")
        XCTAssertTrue(IndexHints.covered([idx("a_idx", [2]), idx("a_b_idx", [2, 3], pred: "(c > 0)")]).isEmpty, "the longer one is partial")
        XCTAssertTrue(IndexHints.covered([idx("a_idx", [2], pred: "(c > 0)"), idx("a_b_idx", [2, 3])]).isEmpty, "the shorter one is partial: it serves other queries")
        XCTAssertTrue(IndexHints.covered([idx("a_idx", [2], am: "hash"), idx("a_b_idx", [2, 3])]).isEmpty, "a hash index is not a btree prefix")
        XCTAssertTrue(IndexHints.covered([idx("a_idx", [2], opts: ["3"]), idx("a_b_idx", [2, 3])]).isEmpty, "another sort order")
        XCTAssertTrue(IndexHints.covered([idx("a_idx", [2], table: "customers"), idx("a_b_idx", [2, 3])]).isEmpty, "another table")
    }

    func testAPlainIndexOnTheColumnsOfAUniqueOneIsCovered() {
        let f = IndexHints.covered([idx("c_plain", [4]), idx("c_uq", [4], unique: true)])
        XCTAssertEqual(f.map(\.title), ["c_plain is covered by the unique c_uq"])
        XCTAssertTrue(IndexHints.covered([idx("c_uq", [4], unique: true), idx("c_uq2", [4], unique: true)]).isEmpty, "two unique ones are the duplicate case")
    }

    // MARK: unused

    func testUnusedNeedsToBeBigAndNeverScannedAndNotRequired() {
        let list = [idx("big_unused", [2], size: 200 << 20), idx("small_unused", [3], size: 1 << 20), idx("used", [4], size: 200 << 20, scans: 5),
                    idx("uq", [5], unique: true, size: 200 << 20), idx("fk", [6], backs: true, size: 200 << 20), idx("broken", [7], valid: false, size: 200 << 20)]
        let f = IndexHints.unused(list, daysOfStatistics: 30)
        XCTAssertEqual(f.map(\.indexes.first!.name), ["big_unused"])
        XCTAssertEqual(f[0].severity, .warning)
        XCTAssertTrue(f[0].detail.contains("The statistics cover 30 days."), f[0].detail)
        XCTAssertEqual(IndexHints.unused(list, daysOfStatistics: 30, minBytes: 0).count, 2, "with no size floor the small one counts too")
    }

    func testFreshStatisticsOnlyMakeItAHint() {
        let f = IndexHints.unused([idx("big_unused", [2])], daysOfStatistics: 0.2)
        XCTAssertEqual(f[0].severity, .ok, "two hours of statistics prove nothing")
        XCTAssertTrue(f[0].detail.contains("only 0.2 days") && f[0].detail.contains("may simply not have been needed yet"), f[0].detail)
        XCTAssertTrue(IndexHints.unused([idx("big_unused", [2])], daysOfStatistics: nil)[0].detail.contains("not known"))
    }

    func testUnusedIsSortedBiggestFirst() {
        let f = IndexHints.unused([idx("small", [2], size: 20 << 20), idx("huge", [3], size: 900 << 20), idx("mid", [4], size: 100 << 20)], daysOfStatistics: 20)
        XCTAssertEqual(f.map { $0.indexes[0].name }, ["huge", "mid", "small"])
    }

    // MARK: sequential scans

    func testABigTableReadInFullFarMoreOftenThanThroughAnIndex() {
        let t = PGTableScans(schema: "public", table: "events", rows: 2_000_000, seqScans: 5_000, indexScans: 30, seqRowsRead: 9_000_000_000)
        let f = IndexHints.sequentialScans([t, PGTableScans(schema: "public", table: "small", rows: 1_000, seqScans: 9_000, indexScans: 0, seqRowsRead: 9_000_000),
                                            PGTableScans(schema: "public", table: "balanced", rows: 2_000_000, seqScans: 600, indexScans: 400, seqRowsRead: 1_000_000_000),
                                            PGTableScans(schema: "public", table: "rare", rows: 2_000_000, seqScans: 20, indexScans: 0, seqRowsRead: 40_000_000)])
        XCTAssertEqual(f.map(\.table), ["public.events"], "small tables, balanced ones and rare scans are not worth a line")
        XCTAssertTrue(f[0].detail.contains("1,800,000 rows each") || f[0].detail.contains((1_800_000).formatted()), f[0].detail)
        XCTAssertTrue(f[0].detail.contains("Top SQL"))
        XCTAssertEqual(f[0].indexes.count, 0)
    }

    func testTheAllInOneReport() {
        let r = IndexReport(indexes: [idx("a1", [2]), idx("a2", [2]), idx("a_b", [2, 3], scans: 4)], tables: [], statsSince: Date().addingTimeInterval(-10 * 86_400), now: Date())
        let kinds = IndexHints.all(r).map(\.kind)
        XCTAssertTrue(kinds.contains(.duplicate)); XCTAssertTrue(kinds.contains(.covered)); XCTAssertTrue(kinds.contains(.unused))
        XCTAssertTrue(IndexHints.all(IndexReport(indexes: [idx("ok", [2], scans: 9)], tables: [], statsSince: nil, now: Date())).isEmpty)
    }
}
