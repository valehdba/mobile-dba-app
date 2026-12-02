import XCTest
import PostgresNIO
@testable import MobileDBA

/// F31 against a real PostgreSQL (TEST_RUNNER_HOLD_SPACE=1, SPACE_PORT; trust authentication): the size the sample records is the size the server reports.
final class SpaceIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func db(user: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_SPACE"] != nil, let port = env["SPACE_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_SPACE / SPACE_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "space"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try db()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func scalarInt(_ sql: String) async throws -> Int64 {
        let d = try db()
        return try await PostgresDirect.withConnection(d, password: "x") { conn in try await PostgresDirect.rows(conn, sql).first!["v"].decode(Int64.self) }
    }

    override func tearDown() async throws {
        if env["HOLD_SPACE"] != nil {
            try? await exec("DROP TABLE IF EXISTS sz_grow")
            try? await exec("DROP DATABASE IF EXISTS sz_other")
            try? await exec("DROP ROLE IF EXISTS sz_user")
        }
    }

    func testTheSampleRecordsTheSizeOfAllTheDatabasesAndItGrowsWithData() async throws {
        let d = try db()
        let first = try await PostgresDirect.metricSample(d, password: "x")
        let size1 = try XCTUnwrap(first.sizeBytes)
        XCTAssertEqual(first.sizeWholeServer, true)
        let reported = try await scalarInt("SELECT sum(pg_database_size(oid))::int8 AS v FROM pg_database WHERE datallowconn")
        XCTAssertEqual(Double(size1), Double(reported), accuracy: 2_000_000, "what the server says, give or take what the checks themselves wrote")
        try await exec("CREATE TABLE sz_grow AS SELECT g, repeat('x', 500) AS pad FROM generate_series(1, 60000) g")          // about 35 MB
        let second = try await PostgresDirect.metricSample(d, password: "x")
        XCTAssertGreaterThan(try XCTUnwrap(second.sizeBytes) - size1, 25_000_000, "the new table shows in the next reading")
    }

    func testAUserWhoMayNotSizeTheOtherDatabasesGetsTheOneItConnectsToAndTheSampleSaysSo() async throws {
        try await exec("CREATE DATABASE sz_other")
        try await exec("REVOKE CONNECT ON DATABASE sz_other FROM PUBLIC")
        try await exec("CREATE ROLE sz_user LOGIN")
        let own = try db(user: "sz_user")
        let s = try await PostgresDirect.metricSample(own, password: "x")
        XCTAssertEqual(s.sizeWholeServer, false, "no right to size sz_other")
        let mine = try await scalarInt("SELECT pg_database_size('postgres')::int8 AS v")
        XCTAssertEqual(Double(try XCTUnwrap(s.sizeBytes)), Double(mine), accuracy: 2_000_000)
        // and the superuser still gets the whole server
        let all = try await PostgresDirect.metricSample(try db(), password: "x")
        XCTAssertEqual(all.sizeWholeServer, true)
        XCTAssertGreaterThan(try XCTUnwrap(all.sizeBytes), try XCTUnwrap(s.sizeBytes), "it includes sz_other")
    }

    @MainActor func testTheSamplesFeedTheStoreAndTheSeriesDoesNotRepeatWithinHalfAnHour() async throws {
        let d = try db()
        let suite = "space-int-\(UUID().uuidString)"; let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("space-int-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(url: dir.appendingPathComponent("history.json"), defaults: defaults, minSpacing: 0)
        for _ in 0 ..< 3 { store.record(try await PostgresDirect.metricSample(d, password: "x"), for: d.id) }
        XCTAssertEqual(store.sizePoints(d.id).count, 1, "three readings seconds apart are one point")
        XCTAssertEqual(store.sizePoints(d.id).first?.wholeServer, true)
    }
}
