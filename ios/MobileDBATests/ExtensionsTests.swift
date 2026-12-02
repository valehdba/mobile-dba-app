import XCTest
import PostgresNIO
@testable import MobileDBA

/// F43: installed against available, what is behind, and the same against real servers (TEST_RUNNER_HOLD_EXT=1, EXT_PORT; trust authentication): PostgreSQL 15, 17 and 18.
final class ExtensionsTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func ext(_ name: String, _ installed: String, _ dflt: String?, schema: String = "public") -> PGExtension {
        PGExtension(name: name, installedVersion: installed, defaultVersion: dflt, schema: schema, comment: nil, relocatable: true)
    }

    // MARK: pure

    func testBehindMissingFilesAndCurrent() {
        XCTAssertTrue(ext("pg_trgm", "1.5", "1.6").updateAvailable)
        XCTAssertFalse(ext("pg_trgm", "1.6", "1.6").updateAvailable)
        XCTAssertFalse(ext("pg_trgm", "1.10", "1.9").updateAvailable, "1.10 is newer than 1.9")
        XCTAssertTrue(ext("pg_stat_statements", "1.9", "1.10").updateAvailable, "1.9 is older than 1.10")
        XCTAssertFalse(ext("x", "1.0", nil).updateAvailable); XCTAssertTrue(ext("x", "1.0", nil).filesMissing)
        XCTAssertFalse(ext("plpgsql", "1.0", nil).filesMissing, "plpgsql is built in")
        XCTAssertEqual(ext("pg_trgm", "1.5", "1.6").updateStatement, "ALTER EXTENSION \"pg_trgm\" UPDATE;")
    }

    func testTheFindings() {
        let r = ExtensionReport(installed: [ext("pg_stat_statements", "1.7", "1.10"), ext("pg_trgm", "1.5", "1.6"), ext("gone", "1.0", nil), ext("pgcrypto", "1.3", "1.3")],
                                available: [PGAvailableExtension(name: "pg_buffercache", defaultVersion: "1.5", comment: nil), PGAvailableExtension(name: "pgstattuple", defaultVersion: "1.5", comment: nil),
                                            PGAvailableExtension(name: "postgis", defaultVersion: "3", comment: nil)], serverVersion: "17.2")
        let f = Extensions.findings(r)
        XCTAssertEqual(f.first?.severity, .warning)
        XCTAssertTrue(f.contains { $0.severity == .warning && $0.text.contains("pg_stat_statements is at 1.7; 1.10 is on the server") && $0.text.contains("ALTER EXTENSION \"pg_stat_statements\" UPDATE;") })
        XCTAssertTrue(f.contains { $0.severity == .ok && $0.text.contains("pg_trgm is at 1.5; 1.6") }, "an ordinary extension behind is an info")
        XCTAssertTrue(f.contains { $0.severity == .warning && $0.text.contains("gone is installed (1.0) but the server has no files") })
        XCTAssertTrue(f.contains { $0.text.contains("pg_buffercache is available but not installed") })
        XCTAssertTrue(f.contains { $0.text.contains("pgstattuple is available") })
        XCTAssertFalse(f.contains { $0.text.contains("postgis") }, "only the usual ones are suggested")
        XCTAssertFalse(f.contains { $0.text.contains("pgcrypto") }, "a current extension is not mentioned")
        XCTAssertTrue(Extensions.findings(ExtensionReport(installed: [ext("pg_trgm", "1.6", "1.6")], available: [], serverVersion: "17")).isEmpty)
    }

    // MARK: real servers

    private func database() throws -> DirectDatabase {
        guard env["HOLD_EXT"] != nil, let port = env["EXT_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_EXT / EXT_PORT not set") }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "ext"; return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func report() async throws -> ExtensionReport { try await DirectBackend(db: try database(), password: "x").extensionReport() }

    func testARealServerReportsWhatIsInstalledAndWhatIsBehind() async throws {
        _ = try database()
        defer { Task { try? await self.exec("DROP EXTENSION IF EXISTS pg_trgm"); try? await self.exec("DROP EXTENSION IF EXISTS pgstattuple") } }
        try await exec("DROP EXTENSION IF EXISTS pg_trgm"); try await exec("DROP EXTENSION IF EXISTS pgstattuple")
        try await exec("CREATE EXTENSION pg_trgm VERSION '1.3'")
        var r = try await report()
        let trgm = try XCTUnwrap(r.installed.first { $0.name == "pg_trgm" })
        XCTAssertEqual(trgm.installedVersion, "1.3")
        XCTAssertTrue(trgm.updateAvailable, "the server has a newer pg_trgm than 1.3: default \(trgm.defaultVersion ?? "nil")")
        XCTAssertNotNil(trgm.comment); XCTAssertEqual(trgm.schema, "public")
        XCTAssertTrue(r.installed.contains { $0.name == "plpgsql" }, "plpgsql is always there")
        XCTAssertFalse(try XCTUnwrap(r.installed.first { $0.name == "plpgsql" }).filesMissing)
        XCTAssertTrue(r.available.contains { $0.name == "pgstattuple" }, "contrib extensions that are not installed are listed as available")
        XCTAssertFalse(r.available.contains { $0.name == "pg_trgm" }, "an installed one is not listed as available")
        let f = Extensions.findings(r)
        XCTAssertTrue(f.contains { $0.text.contains("pg_trgm is at 1.3") }, f.map(\.text).joined(separator: "\n"))
        XCTAssertTrue(f.contains { $0.text.contains("pgstattuple is available but not installed") })
        try await exec("ALTER EXTENSION pg_trgm UPDATE")                       // what the finding says to run
        r = try await report()
        let updated = try XCTUnwrap(r.installed.first { $0.name == "pg_trgm" })
        XCTAssertFalse(updated.updateAvailable, "after the statement the app showed, it is current: \(updated.installedVersion)")
        XCTAssertFalse(Extensions.findings(r).contains { $0.text.contains("pg_trgm is at") })
        let v = try await PostgresDirect.withConnection(try database(), password: "x") { try await PostgresDirect.rows($0, "SELECT current_setting('server_version') AS v").first!["v"].decode(String.self) }
        XCTAssertEqual(r.serverVersion, v)
    }

    func testTheGateRefusesOracle() async throws {
        var d = try database(); d.kind = .oracle
        do { _ = try await DirectBackend(db: d, password: "x").extensionReport(); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}
