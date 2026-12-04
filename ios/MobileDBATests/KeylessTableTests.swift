import XCTest
import PostgresNIO
@testable import MobileDBA

/// F73 against a real catalog (TEST_RUNNER_HOLD_IDX=1, IDX_PORT; trust authentication).
final class KeylessTableTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_IDX"] != nil, let port = env["IDX_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_IDX / IDX_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "keyless"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let tables = ["kl_plain", "kl_pk", "kl_uniq", "kl_pub", "kl_full", "kl_small", "kl_part"]
    private func cleanUp() async {
        guard env["HOLD_IDX"] != nil else { return }
        try? await exec("DROP PUBLICATION IF EXISTS kl_p")
        for t in tables { try? await exec("DROP TABLE IF EXISTS \(t) CASCADE") }
    }
    override func tearDown() async throws { await cleanUp() }

    func testOnlyBigTablesReallyWithoutAKeyAreFound() async throws {
        _ = try database(); await cleanUp()
        func make(_ n: String, _ extra: String = "", rows: Int = 3000) async throws {
            try await exec("CREATE TABLE \(n) (id int, x int\(extra))")
            try await exec("INSERT INTO \(n) SELECT g, g FROM generate_series(1, \(rows)) g")
        }
        try await make("kl_plain")                                                           // found
        try await make("kl_pk", ", PRIMARY KEY (id)")                                        // has a key
        try await make("kl_uniq"); try await exec("CREATE UNIQUE INDEX ON kl_uniq (id)")     // found, with a unique index
        try await make("kl_pub")                                                             // found, published
        try await exec("CREATE PUBLICATION kl_p FOR TABLE kl_pub")
        try await make("kl_full"); try await exec("ALTER TABLE kl_full REPLICA IDENTITY FULL") // has a replica identity
        try await make("kl_small", rows: 50)                                                 // too small
        try await exec("CREATE TABLE kl_part (id int, x int) PARTITION BY RANGE (id)")       // partitioned parent: not an ordinary table
        for t in tables where t != "kl_part" { try await exec("ANALYZE \(t)") }

        let r = try await DirectBackend(db: try database(), password: "x").indexReport()
        let found = IndexHints.all(r).filter { $0.kind == .noPrimaryKey && ($0.table ?? "").hasPrefix("public.kl_") }
        XCTAssertEqual(found.compactMap(\.table), ["public.kl_plain", "public.kl_pub", "public.kl_uniq"], "found: \(found.compactMap(\.table))")
        XCTAssertTrue(found.first { $0.table == "public.kl_pub" }!.detail.contains("part of a publication"))
        XCTAssertFalse(found.first { $0.table == "public.kl_plain" }!.detail.contains("publication"))
        XCTAssertTrue(found.first { $0.table == "public.kl_uniq" }!.detail.contains("USING INDEX"))
        try await exec("ALTER TABLE kl_plain ADD PRIMARY KEY (id)")
        let after = try await DirectBackend(db: try database(), password: "x").indexReport()
        XCTAssertFalse(IndexHints.all(after).contains { $0.table == "public.kl_plain" && $0.kind == .noPrimaryKey }, "a primary key was added: gone")
    }
}
