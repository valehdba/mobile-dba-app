import XCTest
import PostgresNIO
@testable import MobileDBA

/// F45 against a real catalog (TEST_RUNNER_HOLD_TBL=1, TBL_PORT; trust authentication): run on PostgreSQL 15, 17 and 18.
final class TableDetailIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database() throws -> DirectDatabase {
        guard env["HOLD_TBL"] != nil, let port = env["TBL_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_TBL / TBL_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "tbl"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func detail(_ s: String, _ t: String) async throws -> PGTableDetail { try await DirectBackend(db: try database(), password: "x").tableDetail(schema: s, table: t) }

    override func setUp() async throws {
        _ = try database()
        try await exec("DROP SCHEMA IF EXISTS \"Td S\" CASCADE")
        try await exec("CREATE SCHEMA \"Td S\"")
        try await exec("CREATE TABLE \"Td S\".\"Odd T\" (id serial PRIMARY KEY, name text NOT NULL DEFAULT 'x', ref int, CONSTRAINT chk CHECK (ref > 0)) WITH (fillfactor = 70)")
        try await exec("CREATE TABLE \"Td S\".nopk (a int, b text)")
        try await exec("CREATE INDEX odd_name ON \"Td S\".\"Odd T\" (name)")
        try await exec("INSERT INTO \"Td S\".\"Odd T\" (name, ref) SELECT md5(g::text), g FROM generate_series(1, 3000) g")
        try await exec("ANALYZE \"Td S\".\"Odd T\"")
    }
    override func tearDown() async throws {
        guard env["HOLD_TBL"] != nil else { return }
        try? await exec("DROP SCHEMA IF EXISTS \"Td S\" CASCADE")
    }

    func testAnOddlyNamedTableIsReadInFull() async throws {
        let t = try await detail("Td S", "Odd T")
        XCTAssertEqual(t.kind, "table"); XCTAssertEqual(t.owner, "postgres")
        XCTAssertEqual(t.columns?.map(\.name), ["id", "name", "ref"])
        XCTAssertEqual(t.columns?.first { $0.name == "name" }?.notNull, true)
        XCTAssertTrue(t.columns?.first { $0.name == "name" }?.defaultExpr?.contains("'x'") ?? false)
        XCTAssertEqual(t.indexes?.map(\.name).sorted(), ["Odd T_pkey", "odd_name"])
        XCTAssertEqual(t.indexes?.first?.primary, true, "the primary key comes first")
        XCTAssertEqual(Set(t.constraints?.map(\.kind) ?? []), ["primary key", "check"])
        XCTAssertEqual(t.estimatedRows, 3000)
        XCTAssertEqual(t.options, ["fillfactor=70"])
        XCTAssertGreaterThan(t.totalBytes ?? 0, t.heapBytes ?? 0)
        XCTAssertNotNil(t.use?.live); XCTAssertNotNil(t.xidAge)
        XCTAssertTrue(TableDetailRules.findings(t).isEmpty, TableDetailRules.findings(t).map(\.text).joined())
    }

    func testATableWithoutAPrimaryKeyIsFlaggedAndAMissingOneIsAnError() async throws {
        let t = try await detail("Td S", "nopk")
        XCTAssertTrue(TableDetailRules.findings(t).contains { $0.text.contains("No primary key") })
        do { _ = try await detail("Td S", "nothing_here"); XCTFail("should fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("does not exist"), error.localizedDescription) }
    }

    func testAnInjectionAttemptInTheNameIsJustAMissingTable() async throws {
        do { _ = try await detail("public", "x'; DROP TABLE \"Td S\".nopk; --"); XCTFail("should fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("does not exist")) }
        _ = try await detail("Td S", "nopk")
    }

    func testDeadRowsShowUp() async throws {
        try await exec("ALTER TABLE \"Td S\".\"Odd T\" SET (autovacuum_enabled = false)")
        try await exec("DELETE FROM \"Td S\".\"Odd T\" WHERE id <= 2500")
        try await Task.sleep(nanoseconds: 1_500_000_000)       // the statistics collector is not instant
        let t = try await detail("Td S", "Odd T")
        XCTAssertGreaterThanOrEqual(t.use?.dead ?? 0, 2000, "dead \(String(describing: t.use?.dead))")
        XCTAssertTrue(TableDetailRules.findings(t).contains { $0.text.contains("dead") })
    }
}
