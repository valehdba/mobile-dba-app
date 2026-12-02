import XCTest
import PostgresNIO
@testable import MobileDBA

/// Top SQL for the ways pg_stat_statements is really set up (TEST_RUNNER_HOLD_TOPSQL=1, TOPSQL_PORT; a server started with
/// shared_preload_libraries = 'pg_stat_statements'; trust authentication). Added after a report that Top SQL "does not work" although the extension is there:
/// the extension in a schema that is not on the search path, and an extension left at an old version after a server upgrade, both failed with a bare
/// "does not exist".
final class TopSqlSetupTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database(user: String = "postgres", name: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_TOPSQL"] != nil, let port = env["TOPSQL_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_TOPSQL / TOPSQL_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = name; d.username = user; d.name = "ts"
        return d
    }
    private func exec(_ sql: String, db: String = "postgres") async throws {
        let d = try database(name: db)
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func top(user: String = "postgres", db: String = "postgres") async throws -> TopSql {
        try await DirectBackend(db: try database(user: user, name: db), password: "x").topSql(order: .totalTime, limit: 10)
    }

    override func setUp() async throws {
        _ = try database()
        try await exec("DROP EXTENSION IF EXISTS pg_stat_statements")
        try? await exec("DROP ROLE IF EXISTS ts_plain")
        try? await exec("DROP SCHEMA IF EXISTS monitoring CASCADE")
        try? await exec("DROP TABLE IF EXISTS ts_t")
        try await exec("CREATE TABLE ts_t AS SELECT g FROM generate_series(1, 1000) g")
    }
    override func tearDown() async throws {
        guard env["HOLD_TOPSQL"] != nil else { return }
        try? await exec("DROP EXTENSION IF EXISTS pg_stat_statements")
        try? await exec("DROP ROLE IF EXISTS ts_plain")
        try? await exec("DROP SCHEMA IF EXISTS monitoring CASCADE")
        try? await exec("DROP TABLE IF EXISTS ts_t")
        try? await exec("DROP DATABASE IF EXISTS ts_other")
    }

    func testTheOrdinaryCase() async throws {
        try await exec("CREATE EXTENSION pg_stat_statements")
        try await exec("SELECT pg_stat_statements_reset()")          // a shared server has seen thousands of statements: start from none
        try await exec("SELECT count(*) FROM ts_t")
        let r = try await top()
        XCTAssertTrue(r.available, r.reason ?? "")
        XCTAssertTrue(r.statements.contains { $0.query.contains("ts_t") })
    }

    func testTheExtensionInASchemaThatIsNotOnTheSearchPathStillWorks() async throws {
        try await exec("CREATE SCHEMA monitoring")
        try await exec("CREATE EXTENSION pg_stat_statements SCHEMA monitoring")
        try await exec("SELECT monitoring.pg_stat_statements_reset()")
        try await exec("SELECT count(*) FROM ts_t")
        let r = try await top()
        XCTAssertTrue(r.available, "it used to fail with: relation \"pg_stat_statements\" does not exist. " + (r.reason ?? ""))
        XCTAssertTrue(r.statements.contains { $0.query.contains("ts_t") })
        XCTAssertNotNil(r.statsSinceSeconds, "the info view in that schema is read too")
    }

    func testAnExtensionLeftAtAnOldVersionSaysSoAndHowToFixIt() async throws {
        try await exec("CREATE EXTENSION pg_stat_statements VERSION '1.7'")
        let r = try await top()
        XCTAssertFalse(r.available)
        let why = try XCTUnwrap(r.reason)
        XCTAssertTrue(why.contains("version 1.7") && why.contains("ALTER EXTENSION pg_stat_statements UPDATE"), why)
        try await exec("ALTER EXTENSION pg_stat_statements UPDATE")
        try await exec("SELECT count(*) FROM ts_t")
        let updated = try await top()
        XCTAssertTrue(updated.available, "and it works once updated, as the message says")
    }

    func testAUserWithoutAccessIsToldWhatToGrant() async throws {
        try await exec("CREATE SCHEMA monitoring")
        try await exec("CREATE EXTENSION pg_stat_statements SCHEMA monitoring")
        try await exec("CREATE ROLE ts_plain LOGIN")
        let blocked = try await top(user: "ts_plain")
        XCTAssertFalse(blocked.available)
        let why = try XCTUnwrap(blocked.reason)
        XCTAssertTrue(why.contains("GRANT USAGE ON SCHEMA \"monitoring\"") && why.contains("pg_read_all_stats"), why)
        try await exec("GRANT USAGE ON SCHEMA monitoring TO ts_plain")
        try await exec("GRANT pg_read_all_stats TO ts_plain")
        let granted = try await top(user: "ts_plain")
        XCTAssertTrue(granted.available, "and it works with those grants")
    }

    func testAnotherDatabaseWithoutTheExtensionNamesTheDatabase() async throws {
        try await exec("CREATE EXTENSION pg_stat_statements")
        try await exec("DROP DATABASE IF EXISTS ts_other")
        try await exec("CREATE DATABASE ts_other")
        let r = try await top(db: "ts_other")
        XCTAssertFalse(r.available)
        XCTAssertTrue(r.reason?.contains("not installed in database 'ts_other'") == true, r.reason ?? "")
    }

    func testExtensionVersionsAreComparedAsNumbers() {
        XCTAssertTrue(PGExtensionVersion.isOlder("1.7", than: "1.8"))
        XCTAssertTrue(PGExtensionVersion.isOlder("1.0", than: "1.8"))
        XCTAssertFalse(PGExtensionVersion.isOlder("1.8", than: "1.8"))
        XCTAssertFalse(PGExtensionVersion.isOlder("1.10", than: "1.8"), "1.10 is newer than 1.8")
        XCTAssertFalse(PGExtensionVersion.isOlder("1.12", than: "1.9"))
        XCTAssertFalse(PGExtensionVersion.isOlder("2.0", than: "1.8"))
        XCTAssertTrue(PGExtensionVersion.isOlder("1", than: "1.8"))
        XCTAssertFalse(PGExtensionVersion.isOlder("1.8.0", than: "1.8"))
    }
}
