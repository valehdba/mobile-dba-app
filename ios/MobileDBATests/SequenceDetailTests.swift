import XCTest
import PostgresNIO
@testable import MobileDBA

/// F57: the distance to the end measured against the column, the findings and the statements (pure), and a real catalog (TEST_RUNNER_HOLD_SEQ=1, SEQ_PORT).
final class SequenceDetailTests: XCTestCase {
    private func seq(_ name: String = "s", type: String = "integer", last: Int64? = 1000, max: Int64 = 2_147_483_647, inc: Int64 = 1, cycle: Bool = false,
                     table: String? = "public.t", col: String? = "id", colType: String? = "integer", identity: Bool = false) -> PGSequenceDetail {
        PGSequenceDetail(schema: "public", name: name, dataType: type, lastValue: last, minValue: 1, maxValue: max, increment: inc, cycle: cycle, ownerTable: table, ownerColumn: col, columnType: colType, identity: identity)
    }
    private func f(_ s: PGSequenceDetail, _ l: AlertLimits = .standard) -> [SequenceFinding] { SequenceRules.findings([s], limits: l) }

    func testTheDistanceIsMeasuredAgainstTheSmallerOfSequenceAndColumn() {
        XCTAssertEqual(seq(last: 1_073_741_824).fraction ?? 0, 0.5, accuracy: 0.001)
        let mismatch = seq(type: "bigint", last: 2_000_000_000, max: Int64.max, colType: "integer")
        XCTAssertEqual(mismatch.fraction ?? 0, 0.931, accuracy: 0.001, "the bigint sequence is nowhere near its end but the integer column is")
        XCTAssertEqual(mismatch.effectiveMax, 2_147_483_647); XCTAssertTrue(mismatch.columnSmallerThanSequence)
        XCTAssertEqual(seq(type: "bigint", last: 2_000_000_000, max: Int64.max, colType: "bigint").fraction ?? 1, 0.0, accuracy: 0.001)
        XCTAssertEqual(seq(type: "bigint", last: 100, max: Int64.max, colType: "smallint").effectiveMax, 32_767)
    }
    func testUnusedCyclingAndDescendingSequences() {
        XCTAssertNil(seq(last: nil).fraction, "never used"); XCTAssertNil(seq(last: 2_000_000_000, cycle: true).fraction, "a cycling sequence wraps, it does not run out")
        let down = PGSequenceDetail(schema: "public", name: "d", dataType: "integer", lastValue: 100, minValue: 1, maxValue: 1000, increment: -1, cycle: false, ownerTable: nil, ownerColumn: nil, columnType: nil, identity: false)
        XCTAssertEqual(down.fraction ?? 0, 0.9, accuracy: 0.01, "counting down from the maximum")
    }
    func testAnIntegerSerialNearTheEndGetsTheWideningStatements() {
        let r = f(seq(last: 2_000_000_000))
        XCTAssertEqual(r.count, 1); XCTAssertEqual(r[0].severity, .warning, "93 % is under the 95 % critical limit")
        XCTAssertEqual(f(seq(last: 2_100_000_000)).first?.severity, .critical)
        XCTAssertEqual(r[0].statements, ["ALTER SEQUENCE \"public\".\"s\" AS bigint;", "ALTER TABLE \"public\".\"t\" ALTER COLUMN \"id\" TYPE bigint;"])
        XCTAssertTrue(r[0].text.contains("93 % used") && r[0].text.contains("rewrites the table and locks it"), r[0].text)
    }
    func testABigintSequenceOnAnIntegerColumnOnlyNeedsTheColumnWidened() {
        let r = f(seq(type: "bigint", last: 2_000_000_000, max: Int64.max, colType: "integer"))
        XCTAssertEqual(r[0].statements, ["ALTER TABLE \"public\".\"t\" ALTER COLUMN \"id\" TYPE bigint;"])
        XCTAssertTrue(r[0].text.contains("because the column public.t.id is integer"), r[0].text)
    }
    func testWarningThenCriticalFollowTheDatabaseLimits() {
        XCTAssertTrue(f(seq(last: 1_000_000_000)).isEmpty)
        XCTAssertEqual(f(seq(last: 1_900_000_000)).first?.severity, .warning)
        var l = AlertLimits(); l.sequenceWarn = 50; l.sequenceCritical = 60
        XCTAssertEqual(f(seq(last: 1_400_000_000), l).first?.severity, .critical)
    }
    func testTheTrapIsReportedBeforeItIsClose() {
        let r = f(seq(type: "bigint", last: 50, max: Int64.max, colType: "integer"))
        XCTAssertEqual(r.count, 1); XCTAssertTrue(r[0].text.contains("inserts will fail at \(Int64(2_147_483_647).formatted())"), r[0].text)
        XCTAssertTrue(f(seq(type: "bigint", last: 50, max: Int64.max, colType: "bigint")).isEmpty)
    }
    func testAnUnownedIntegerSequenceOnlyGetsTheSequenceStatement() {
        let r = f(seq(last: 2_000_000_000, table: nil, col: nil, colType: nil))
        XCTAssertEqual(r[0].statements, ["ALTER SEQUENCE \"public\".\"s\" AS bigint;"]); XCTAssertTrue(r[0].text.contains("Not tied to a column"))
        XCTAssertTrue(f(seq(type: "bigint", last: Int64.max / 10 * 9, max: Int64.max, table: nil, col: nil, colType: nil)).first?.statements.isEmpty ?? false, "a bigint sequence has nothing to widen")
    }
    func testADescendingSequenceCountsTheValuesLeftTowardItsMinimum() {
        let s = PGSequenceDetail(schema: "public", name: "d", dataType: "bigint", lastValue: -950, minValue: -1000, maxValue: 0, increment: -1, cycle: false, ownerTable: nil, ownerColumn: nil, columnType: nil, identity: false)
        let f = SequenceRules.findings([s])
        XCTAssertEqual(f.count, 1); XCTAssertTrue(f[0].text.contains("95 % used (\(Int64(50).formatted()) values left"), f[0].text)
    }
    func testNamesAreQuoted() {
        let s = PGSequenceDetail(schema: "My\"S", name: "o'x", dataType: "integer", lastValue: 2_100_000_000, minValue: 1, maxValue: 2_147_483_647, increment: 1, cycle: false, ownerTable: "My\"S.T t", ownerColumn: "a\"b", columnType: "integer", identity: false)
        let st = SequenceRules.findings([s])[0].statements
        XCTAssertEqual(st[0], "ALTER SEQUENCE \"My\"\"S\".\"o'x\" AS bigint;"); XCTAssertEqual(st[1], "ALTER TABLE \"My\"\"S\".\"T t\" ALTER COLUMN \"a\"\"b\" TYPE bigint;")
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_SEQ"] != nil, let port = env["SEQ_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_SEQ / SEQ_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "seq"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let tables = ["sq_a", "sq_b", "sq_c", "sq_d", "sq_e"]
    private func cleanUp() async {
        guard env["HOLD_SEQ"] != nil else { return }
        for t in tables { try? await exec("DROP TABLE IF EXISTS \(t) CASCADE") }
        for q in ["sq_b_seq", "sq_e_seq", "sq_f_seq"] { try? await exec("DROP SEQUENCE IF EXISTS \(q)") }
    }
    override func tearDown() async throws { await cleanUp() }

    func testARealCatalogMeasuresAgainstTheColumnAndWritesTheStatements() async throws {
        _ = try database(); await cleanUp()
        try await exec("CREATE TABLE sq_a (id serial PRIMARY KEY)"); try await exec("SELECT setval('sq_a_id_seq', 2000000000)")                          // integer everywhere, 93 %
        try await exec("CREATE SEQUENCE sq_b_seq AS bigint"); try await exec("CREATE TABLE sq_b (id integer DEFAULT nextval('sq_b_seq'))"); try await exec("ALTER SEQUENCE sq_b_seq OWNED BY sq_b.id")
        try await exec("SELECT setval('sq_b_seq', 2100000000)")                                                                                            // bigint sequence, integer column
        try await exec("CREATE TABLE sq_c (id bigserial PRIMARY KEY)"); try await exec("SELECT setval('sq_c_id_seq', 5000000000000000000)")               // bigint everywhere, 54 %
        try await exec("CREATE TABLE sq_d (id integer GENERATED ALWAYS AS IDENTITY)"); try await exec("SELECT setval(pg_get_serial_sequence('sq_d', 'id'), 2100000000)")  // identity
        try await exec("CREATE TABLE sq_e (id serial)"); try await exec("CREATE SEQUENCE sq_e_seq CYCLE"); try await exec("SELECT setval('sq_e_seq', 2000000000)")
        try await exec("CREATE SEQUENCE sq_f_seq")                                                                                                          // never used

        let all = try await DirectBackend(db: try database(), password: "x").sequenceDetails()
        func s(_ n: String) throws -> PGSequenceDetail { try XCTUnwrap(all.first { $0.name == n }, "\(n) in \(all.map(\.name))") }
        let a = try s("sq_a_id_seq"); XCTAssertEqual(a.ownerTable, "public.sq_a"); XCTAssertEqual(a.ownerColumn, "id"); XCTAssertEqual(a.columnType, "integer"); XCTAssertEqual(a.dataType, "integer")
        XCTAssertEqual(try s("sq_b_seq").dataType, "bigint"); XCTAssertEqual(try s("sq_b_seq").columnType, "integer"); XCTAssertEqual(try s("sq_b_seq").ownerColumn, "id")
        XCTAssertTrue(try s("sq_d_id_seq").identity); XCTAssertEqual(try s("sq_d_id_seq").columnType, "integer")
        XCTAssertNil(try s("sq_f_seq").lastValue); XCTAssertNil(try s("sq_f_seq").ownerColumn)
        XCTAssertTrue(try s("sq_e_seq").cycle)

        let found = SequenceRules.findings(all)
        func text(_ n: String) -> SequenceFinding? { found.first { $0.sequence == "public.\(n)" } }
        XCTAssertEqual(text("sq_a_id_seq")?.statements, ["ALTER SEQUENCE \"public\".\"sq_a_id_seq\" AS bigint;", "ALTER TABLE \"public\".\"sq_a\" ALTER COLUMN \"id\" TYPE bigint;"])
        XCTAssertEqual(text("sq_b_seq")?.statements, ["ALTER TABLE \"public\".\"sq_b\" ALTER COLUMN \"id\" TYPE bigint;"]); XCTAssertEqual(text("sq_b_seq")?.severity, .critical)
        XCTAssertNotNil(text("sq_d_id_seq")); XCTAssertNil(text("sq_c_id_seq"), "bigint all the way"); XCTAssertNil(text("sq_e_seq"), "cycles"); XCTAssertNil(text("sq_f_seq"), "never used")
    }
}
