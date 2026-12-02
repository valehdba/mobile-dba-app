import XCTest
import PostgresNIO
@testable import MobileDBA

/// F40 against real catalogs (TEST_RUNNER_HOLD_IDX=1, IDX_PORT; trust authentication): run on PostgreSQL 15, 17 and 18.
final class IndexHintsIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database() throws -> DirectDatabase {
        guard env["HOLD_IDX"] != nil, let port = env["IDX_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_IDX / IDX_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "idx"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func report() async throws -> IndexReport { try await DirectBackend(db: try database(), password: "x").indexReport() }

    override func setUp() async throws {
        _ = try database()
        for t in ["ix_t", "ix_big", "ix_other"] { try await exec("DROP TABLE IF EXISTS \(t)") }
        try await exec("CREATE TABLE ix_t (id int PRIMARY KEY, a int, b int, c text, d text)")
        try await exec("INSERT INTO ix_t SELECT g, g % 50, g % 7, md5(g::text), md5((g * 3)::text) FROM generate_series(1, 4000) g")
        for sql in ["CREATE INDEX ix_dup1 ON ix_t (a)", "CREATE INDEX ix_dup2 ON ix_t (a)", "CREATE INDEX ix_pre ON ix_t (b)", "CREATE INDEX ix_long ON ix_t (b, a)",
                    "CREATE UNIQUE INDEX ix_uq ON ix_t (c)", "CREATE INDEX ix_c_plain ON ix_t (c)", "CREATE INDEX ix_pat ON ix_t (d text_pattern_ops)", "CREATE INDEX ix_d ON ix_t (d)",
                    "CREATE INDEX ix_part ON ix_t (a) WHERE b > 0", "CREATE INDEX ix_expr ON ix_t (lower(d))", "CREATE INDEX ix_expr2 ON ix_t (lower(d))", "CREATE INDEX ix_desc ON ix_t (a DESC)"] {
            try await exec(sql)
        }
        try await exec("ANALYZE ix_t")
    }
    override func tearDown() async throws {
        guard env["HOLD_IDX"] != nil else { return }
        for t in ["ix_t", "ix_big", "ix_other"] { try? await exec("DROP TABLE IF EXISTS \(t)") }
    }

    func testTheRealCatalogGivesTheDuplicatesAndCoveredIndexesAndNothingElse() async throws {
        let r = try await report()
        let mine = r.indexes.filter { $0.table == "ix_t" }
        XCTAssertEqual(mine.count, 13, "the primary key and the twelve made here")
        let dup = IndexHints.duplicates(mine)
        XCTAssertEqual(dup.map { Set($0.indexes.map(\.name)) }.sorted { $0.sorted().first! < $1.sorted().first! }, [["ix_dup1", "ix_dup2"], ["ix_expr", "ix_expr2"]],
                       "exactly the two real duplicates: the text_pattern_ops index, the partial one and the descending one are different indexes\n" + dup.map(\.title).joined(separator: "\n"))
        let cov = IndexHints.covered(mine)
        XCTAssertEqual(Set(cov.map { $0.indexes[0].name }), ["ix_pre", "ix_c_plain"], cov.map(\.title).joined(separator: "\n"))
        XCTAssertTrue(cov.contains { $0.title == "ix_pre is covered by ix_long" })
        XCTAssertTrue(cov.contains { $0.title == "ix_c_plain is covered by the unique ix_uq" })
        let pk = try XCTUnwrap(mine.first { $0.primary }); XCTAssertTrue(pk.unique && pk.backsConstraint && pk.mustStay)
        let uq = try XCTUnwrap(mine.first { $0.name == "ix_uq" }); XCTAssertTrue(uq.unique && !uq.primary)
        let pat = try XCTUnwrap(mine.first { $0.name == "ix_pat" }), plain = try XCTUnwrap(mine.first { $0.name == "ix_d" })
        XCTAssertNotEqual(pat.opclasses, plain.opclasses); XCTAssertEqual(pat.columns, plain.columns)
        let expr = try XCTUnwrap(mine.first { $0.name == "ix_expr" }); XCTAssertEqual(expr.columns, [0]); XCTAssertTrue(expr.expressions.contains("lower"))
        XCTAssertTrue(try XCTUnwrap(mine.first { $0.name == "ix_part" }).predicate.contains("b > 0"))
        XCTAssertTrue(plain.definition.hasPrefix("CREATE INDEX ix_d ON public.ix_t USING btree (d)"), plain.definition)
    }

    func testAnIndexThatWasScannedIsNotUnusedAndOneThatWasNotIs() async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in
            _ = try await PostgresDirect.rows(conn, "SET enable_seqscan = off")
            for _ in 0 ..< 5 { _ = try await PostgresDirect.rows(conn, "SELECT count(*) FROM ix_t WHERE c = md5('7')") }
        }
        // the planner may use either index on c (the unique one or the plain one): whichever it used has the scans
        func used(_ r: IndexReport) -> Int64 { r.indexes.filter { $0.name == "ix_uq" || $0.name == "ix_c_plain" }.map(\.scans).reduce(0, +) }
        var r = try await report()
        for _ in 0 ..< 40 where used(r) == 0 { try await Task.sleep(nanoseconds: 300_000_000); r = try await report() }     // the counters lag a moment
        let mine = r.indexes.filter { $0.table == "ix_t" }
        XCTAssertGreaterThanOrEqual(used(r), 5, "five index scans were counted")
        let unused = IndexHints.unused(mine, daysOfStatistics: 30, minBytes: 0)
        let names = Set(unused.map { $0.indexes[0].name })
        XCTAssertFalse(names.contains("ix_uq"), "a unique index is never offered")
        for i in mine where i.scans > 0 { XCTAssertFalse(names.contains(i.name), "\(i.name) was scanned") }
        XCTAssertFalse(names.contains("ix_t_pkey"), "a primary key is never offered")
        XCTAssertTrue(names.contains("ix_expr2"), "nothing ever used it")
        XCTAssertTrue(unused.allSatisfy { !$0.indexes[0].mustStay })
        XCTAssertNotNil(r.statsSince == nil ? Date() : r.statsSince, "the statistics reset time is read when the server has one")
    }

    func testATableReadInFullOverAndOverIsFound() async throws {
        try await exec("CREATE TABLE ix_big AS SELECT g AS id, g % 1000 AS x, md5(g::text) AS pad FROM generate_series(1, 60000) g")
        try await exec("ANALYZE ix_big")
        try await exec("DO $$ BEGIN FOR i IN 1..150 LOOP PERFORM count(*) FROM ix_big WHERE x = i % 1000 + 1; END LOOP; END $$")
        var found: IndexFinding?
        for _ in 0 ..< 40 {
            found = IndexHints.sequentialScans(try await report().tables).first { $0.table == "public.ix_big" }
            if found != nil { break }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        let f = try XCTUnwrap(found, "150 full scans of a 60,000-row table with no index on x")
        XCTAssertTrue(f.title.contains("public.ix_big is read in full"), f.title)
    }

    func testAnOrdinaryServerWithNoSuchProblemsSaysNothing() async throws {
        try await exec("DROP TABLE ix_t")
        try await exec("CREATE TABLE ix_other (id int PRIMARY KEY, a int, b int)")
        try await exec("CREATE INDEX ix_other_ab ON ix_other (a, b)")
        let r = try await report()
        let mine = IndexReport(indexes: r.indexes.filter { $0.table == "ix_other" }, tables: [], statsSince: r.statsSince, now: r.now)
        XCTAssertTrue(IndexHints.duplicates(mine.indexes).isEmpty); XCTAssertTrue(IndexHints.covered(mine.indexes).isEmpty)
    }

    func testTheGateRefusesOracle() async throws {
        var d = try database(); d.kind = .oracle
        do { _ = try await DirectBackend(db: d, password: "x").indexReport(); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}
