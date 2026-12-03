import XCTest
import PostgresNIO
@testable import MobileDBA

/// F50: the rules (pure) and the estimate against a real catalog (TEST_RUNNER_HOLD_BLOAT=1, BLOAT_PORT; trust authentication; the exact number is checked
/// against what is really in the table).
final class BloatEstimateTests: XCTestCase {
    private func row(_ name: String, heap: Int64, wasted: Int64, na: Bool = false) -> BloatRow { BloatRow(schema: "public", table: name, heapBytes: heap, wastedBytes: wasted, unreliable: na) }

    func testOnlyBigAndSubstantialWasteIsNotable() {
        let rows = [row("a", heap: 100 << 20, wasted: 60 << 20), row("small", heap: 10 << 20, wasted: 6 << 20), row("lowpct", heap: 1 << 30, wasted: 100 << 20),
                    row("unsure", heap: 100 << 20, wasted: 90 << 20, na: true), row("b", heap: 200 << 20, wasted: 80 << 20)]
        XCTAssertEqual(BloatRules.notable(rows).map(\.table), ["b", "a"], "biggest waste first; small, low-share and unreliable ones left out")
    }
    func testTheFindingNamesTheWorstAndCountsTheRest() {
        let f = BloatRules.findings([row("a", heap: 100 << 20, wasted: 60 << 20), row("b", heap: 200 << 20, wasted: 80 << 20)])
        XCTAssertEqual(f.count, 1); XCTAssertEqual(f[0].severity, .warning)
        XCTAssertTrue(f[0].text.contains("public.b is about 40 %") && f[0].text.contains("1 more"), f[0].text)
        XCTAssertTrue(BloatRules.findings([row("x", heap: 100 << 20, wasted: 1 << 20)]).isEmpty)
    }
    func testHalfOfAGigabyteTableWastedIsOnlyCriticalWhenItIsBig() {
        XCTAssertEqual(BloatRules.findings([row("a", heap: 4 << 30, wasted: 3 << 30)]).first?.severity, .critical)
        XCTAssertEqual(BloatRules.findings([row("a", heap: 400 << 20, wasted: 300 << 20)]).first?.severity, .warning)
    }
    func testTheFractionIsClamped() {
        XCTAssertEqual(row("a", heap: 100, wasted: 500).fraction, 1); XCTAssertEqual(row("a", heap: 0, wasted: 5).fraction, 0)
    }

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_BLOAT"] != nil, let port = env["BLOAT_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_BLOAT / BLOAT_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "bloat"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }

    override func tearDown() async throws { if env["HOLD_BLOAT"] != nil { for t in ["bl_half", "bl_full", "bl_tiny"] { try? await exec("DROP TABLE IF EXISTS \(t)") } } }

    func testAHalfDeletedTableIsAboutHalfEmptyAndAFullOneIsNot() async throws {
        _ = try database()
        for t in ["bl_half", "bl_full", "bl_tiny"] { try await exec("DROP TABLE IF EXISTS \(t)") }
        try await exec("CREATE TABLE bl_half (id int, a text, b numeric, c timestamptz DEFAULT now())")
        try await exec("INSERT INTO bl_half SELECT g, md5(g::text), g, now() FROM generate_series(1, 200000) g")
        try await exec("CREATE TABLE bl_full AS SELECT * FROM bl_half")
        try await exec("CREATE TABLE bl_tiny AS SELECT * FROM bl_half LIMIT 100")
        try await exec("DELETE FROM bl_half WHERE id % 2 = 0"); try await exec("VACUUM bl_half")
        for t in ["bl_half", "bl_full", "bl_tiny"] { try await exec("ANALYZE \(t)") }
        let rows = try await DirectBackend(db: try database(), password: "x").bloatEstimate()
        let half = try XCTUnwrap(rows.first { $0.table == "bl_half" }, rows.map(\.id).joined(separator: ", "))
        XCTAssertEqual(half.fraction, 0.5, accuracy: 0.08, "wasted \(half.wastedBytes) of \(half.heapBytes)")
        let full = try XCTUnwrap(rows.first { $0.table == "bl_full" })
        XCTAssertLessThan(full.fraction, 0.10)
        XCTAssertFalse(rows.contains { $0.table == "bl_tiny" }, "a table under 1 MiB is not listed")
        XCTAssertFalse(half.unreliable)
        let found = BloatRules.notable(rows).map(\.table)
        XCTAssertTrue(found.contains("bl_half") && !found.contains("bl_full"), found.joined(separator: ", "))
    }
}
