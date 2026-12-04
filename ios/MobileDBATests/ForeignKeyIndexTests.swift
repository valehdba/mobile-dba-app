import XCTest
import PostgresNIO
@testable import MobileDBA

/// F56: foreign keys without an index. The rule (pure) and a real catalog (TEST_RUNNER_HOLD_IDX=1, IDX_PORT; trust authentication).
final class ForeignKeyIndexTests: XCTestCase {
    private func idx(_ table: String, _ cols: [Int], am: String = "btree", pred: String = "", exprs: String = "", valid: Bool = true) -> PGIndexInfo {
        PGIndexInfo(schema: "public", table: table, name: "i_\(table)_\(cols.map(String.init).joined())", definition: "", accessMethod: am, columns: cols, opclasses: cols.map { _ in "int4_ops" },
                    collations: cols.map { _ in "0" }, options: cols.map { _ in "0" }, predicate: pred, expressions: exprs, unique: false, primary: false, valid: valid, backsConstraint: false, sizeBytes: 0, scans: 0)
    }
    private func fk(_ table: String, _ cols: [Int], names: [String]? = nil, rows: Int64 = 50_000) -> PGForeignKey {
        PGForeignKey(name: "fk_\(table)", schema: "public", table: table, columns: cols, columnNames: names ?? cols.map { "c\($0)" }, referenced: "public.parent", rows: rows)
    }
    private func f(_ fks: [PGForeignKey], _ idxs: [PGIndexInfo]) -> [IndexFinding] { IndexHints.foreignKeysWithoutIndex(fks, indexes: idxs) }

    func testAnUnindexedForeignKeyIsFoundWithTheStatementToBuildTheIndex() {
        let r = f([fk("child", [2], names: ["parent_id"])], [])
        XCTAssertEqual(r.count, 1); XCTAssertEqual(r[0].kind, .foreignKey); XCTAssertEqual(r[0].severity, .warning)
        XCTAssertEqual(r[0].statement, "CREATE INDEX CONCURRENTLY ON public.child (parent_id);")
        XCTAssertTrue(r[0].title.contains("public.child (parent_id) has no index for its foreign key to public.parent"), r[0].title)
    }
    func testAnIndexWithTheKeyColumnsFirstServesIt() {
        XCTAssertTrue(f([fk("child", [2])], [idx("child", [2])]).isEmpty)
        XCTAssertTrue(f([fk("child", [2])], [idx("child", [2, 5])]).isEmpty, "the key is the leading column of a longer index")
        XCTAssertTrue(f([fk("child", [2, 3])], [idx("child", [3, 2])]).isEmpty, "the order of a composite key does not matter")
        XCTAssertTrue(f([fk("child", [2, 3])], [idx("child", [3, 2, 9])]).isEmpty)
    }
    func testAnIndexThatDoesNotLeadWithTheKeyDoesNot() {
        XCTAssertEqual(f([fk("child", [2])], [idx("child", [1, 2])]).count, 1, "the key is the second column")
        XCTAssertEqual(f([fk("child", [2, 3])], [idx("child", [2, 9, 3])]).count, 1, "the first two columns are not the key")
        XCTAssertEqual(f([fk("child", [2, 3])], [idx("child", [2])]).count, 1, "only part of the key")
    }
    func testPartialExpressionInvalidAndOtherTableIndexesDoNotCount() {
        for bad in [idx("child", [2], pred: "x > 0"), idx("child", [2], exprs: "lower(a)"), idx("child", [0]), idx("child", [2], valid: false), idx("other", [2]), idx("child", [2], am: "gin")] {
            XCTAssertEqual(f([fk("child", [2])], [bad]).count, 1)
        }
        XCTAssertTrue(f([fk("child", [2])], [idx("child", [2], am: "hash")]).isEmpty, "a hash index serves a single-column key")
        XCTAssertEqual(f([fk("child", [2, 3])], [idx("child", [2, 3], am: "hash")]).count, 1, "hash indexes have one column")
    }
    func testSmallTablesAreNotWorthALine() {
        XCTAssertTrue(f([fk("child", [2], rows: 500)], []).isEmpty); XCTAssertEqual(f([fk("child", [2], rows: 10_000)], []).count, 1)
        XCTAssertTrue(f([fk("child", [], rows: 99_999)], []).isEmpty, "a key with no columns is not a key")
    }
    func testItIsPartOfTheIndexReport() {
        let r = IndexReport(indexes: [], tables: [], statsSince: nil, now: Date(), foreignKeys: [fk("child", [2])])
        XCTAssertTrue(IndexHints.all(r).contains { $0.kind == .foreignKey })
        XCTAssertTrue(IndexHints.all(IndexReport(indexes: [], tables: [], statsSince: nil, now: Date())).isEmpty, "older callers have no foreign keys")
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_IDX"] != nil, let port = env["IDX_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_IDX / IDX_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "fk"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let tables = ["fk_a", "fk_b", "fk_c", "fk_d", "fk_e", "fk_f", "fk_g", "fk_parent"]
    private func cleanUp() async { guard env["HOLD_IDX"] != nil else { return }; for t in tables { try? await exec("DROP TABLE IF EXISTS \(t) CASCADE") } }
    override func tearDown() async throws { await cleanUp() }

    func testARealCatalogFindsExactlyTheUnservedKeys() async throws {
        _ = try database(); await cleanUp()
        try await exec("CREATE TABLE fk_parent (id int, k1 int, k2 int, PRIMARY KEY (id), UNIQUE (k1, k2))")
        try await exec("INSERT INTO fk_parent SELECT g, g, g FROM generate_series(1, 20000) g")
        func child(_ n: String, _ cols: String, _ fkSQL: String, rows: Int = 20000) async throws {
            try await exec("CREATE TABLE \(n) (id int, \(cols), x int)")
            try await exec("INSERT INTO \(n) SELECT g, g, g, 1 FROM generate_series(1, \(rows)) g")
            try await exec("ALTER TABLE \(n) ADD FOREIGN KEY \(fkSQL)")
        }
        try await child("fk_a", "pid int, pid2 int", "(pid) REFERENCES fk_parent (id)")                                      // no index: found
        try await child("fk_b", "pid int, pid2 int", "(pid) REFERENCES fk_parent (id)"); try await exec("CREATE INDEX ON fk_b (pid)")   // served
        try await child("fk_c", "a int, b int", "(a, b) REFERENCES fk_parent (k1, k2)"); try await exec("CREATE INDEX ON fk_c (b, a)")  // served, other order
        try await child("fk_d", "a int, b int", "(a, b) REFERENCES fk_parent (k1, k2)"); try await exec("CREATE INDEX ON fk_d (a, x, b)") // not served: found
        try await child("fk_e", "pid int, pid2 int", "(pid) REFERENCES fk_parent (id)"); try await exec("CREATE INDEX ON fk_e (pid) WHERE x > 0") // partial: found
        try await child("fk_f", "pid int, pid2 int", "(pid) REFERENCES fk_parent (id)", rows: 100)                              // small: not listed
        try await child("fk_g", "pid int, pid2 int", "(pid) REFERENCES fk_parent (id)"); try await exec("CREATE INDEX ON fk_g (id, pid)")  // second column: found
        for t in tables { try await exec("ANALYZE \(t)") }

        let r = try await DirectBackend(db: try database(), password: "x").indexReport()
        let found = Set(IndexHints.all(r).filter { $0.kind == .foreignKey }.compactMap(\.table).filter { $0.hasPrefix("public.fk_") })
        XCTAssertEqual(found, ["public.fk_a", "public.fk_d", "public.fk_e", "public.fk_g"], "found: \(found.sorted())")
        let d = try XCTUnwrap(IndexHints.all(r).first { $0.table == "public.fk_d" })
        XCTAssertEqual(d.statement, "CREATE INDEX CONCURRENTLY ON public.fk_d (a, b);", "the columns in the key's order")
        XCTAssertEqual(r.foreignKeys.first { $0.table == "fk_c" }?.columnNames, ["a", "b"])
    }

    // F73: tables without a primary key
    func testKeylessTablesAreFoundOnlyWhenBigEnoughAndSaySoWhenPublished() {
        func t(_ n: String, rows: Int64 = 5_000, uniq: Bool = false, pub: Bool = false) -> PGKeylessTable { PGKeylessTable(schema: "public", table: n, rows: rows, hasUniqueIndex: uniq, published: pub) }
        XCTAssertTrue(IndexHints.tablesWithoutPrimaryKey([t("tiny", rows: 999)]).isEmpty)
        let plain = IndexHints.tablesWithoutPrimaryKey([t("b"), t("a", uniq: true), t("c", pub: true)])
        XCTAssertEqual(plain.map(\.table), ["public.a", "public.b", "public.c"], "sorted by name")
        XCTAssertEqual(plain[0].kind, .noPrimaryKey); XCTAssertEqual(plain[0].severity, .warning)
        XCTAssertTrue(plain[0].detail.contains("USING INDEX") && !plain[0].detail.contains("publication"), plain[0].detail)
        XCTAssertTrue(plain[1].detail.contains("ADD PRIMARY KEY (...)"), plain[1].detail)
        XCTAssertTrue(plain[2].detail.contains("part of a publication"), plain[2].detail)
        XCTAssertEqual(IndexHints.tablesWithoutPrimaryKey((0..<40).map { t("t\($0)") }).count, 30, "capped")
    }
}
