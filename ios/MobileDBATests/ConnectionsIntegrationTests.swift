import XCTest
import PostgresNIO
@testable import MobileDBA

/// F34 against a real PostgreSQL (TEST_RUNNER_HOLD_CONNS=1, CONNS_PORT; trust authentication): connections of two users and two applications, some active,
/// some idle, one idle in a transaction, are grouped as they really are.
final class ConnectionsIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func server(user: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_CONNS"] != nil, let port = env["CONNS_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_CONNS / CONNS_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "conns"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try server()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }

    override func setUp() async throws {
        _ = try server()
        for r in ["conn_a", "conn_b"] { try await exec("DROP ROLE IF EXISTS \(r)"); try await exec("CREATE ROLE \(r) LOGIN") }
    }
    override func tearDown() async throws {
        if env["HOLD_CONNS"] != nil {
            // the held sessions keep running their pg_sleep after the Swift task is cancelled: end them, or the next test class waits behind their snapshots
            try? await exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename IN ('conn_a', 'conn_b')")
            for r in ["conn_a", "conn_b"] { try? await exec("DROP ROLE IF EXISTS \(r)") }
        }
    }

    /// Opens a connection as `user` named `app`, runs `setup`, and keeps it open until `release` is called.
    private func hold(user: String, app: String, setup: [String], then release: Gate) -> Task<Void, Never> {
        Task {
            guard let d = try? server(user: user) else { return }
            try? await PostgresDirect.withConnection(d, password: "x") { conn in
                _ = try await PostgresDirect.rows(conn, "SET application_name = '\(app)'")
                for s in setup { _ = try? await PostgresDirect.rows(conn, s) }
                await release.wait(seconds: 40)
            }
        }
    }

    func testRealConnectionsAreGroupedAsTheyAre() async throws {
        let release = Gate()
        var tasks: [Task<Void, Never>] = []
        for _ in 0 ..< 3 { tasks.append(hold(user: "conn_a", app: "billing", setup: [], then: release)) }                              // idle
        for _ in 0 ..< 2 { tasks.append(hold(user: "conn_a", app: "reports", setup: ["SELECT pg_sleep(30)"], then: release)) }          // active
        tasks.append(hold(user: "conn_b", app: "billing", setup: ["BEGIN", "SELECT 1"], then: release))                                // idle in transaction
        defer { Task { await release.open() }; tasks.forEach { $0.cancel() } }

        let d = try server()
        let backend = DirectBackend(db: d, password: "x")
        var sessions: [DBSession] = []
        for _ in 0 ..< 40 {
            try await Task.sleep(nanoseconds: 250_000_000)
            sessions = try await backend.sessions(minSeconds: 0).filter { $0.user == "conn_a" || $0.user == "conn_b" }
            if sessions.count == 6, ConnectionGroups.totals(sessions).active == 2 { break }
        }
        XCTAssertEqual(sessions.count, 6)

        let byUser = ConnectionGroups.group(sessions, by: .user)
        let a = try XCTUnwrap(byUser.first { $0.key == "conn_a" }), b = try XCTUnwrap(byUser.first { $0.key == "conn_b" })
        XCTAssertEqual(a.total, 5); XCTAssertEqual(a.active, 2); XCTAssertEqual(a.idle, 3)
        XCTAssertEqual(b.total, 1); XCTAssertEqual(b.idleInTransaction, 1)
        XCTAssertNotNil(b.oldestIdleInTransaction)

        let byApp = ConnectionGroups.group(sessions, by: .application)
        XCTAssertEqual(byApp.first { $0.key == "billing" }?.total, 4)
        XCTAssertEqual(byApp.first { $0.key == "reports" }?.total, 2)
        XCTAssertEqual(byApp.first { $0.key == "reports" }?.active, 2)

        let byClient = ConnectionGroups.group(sessions, by: .client)
        XCTAssertEqual(byClient.map(\.key), ["127.0.0.1"], "one client address, written without /32")
        XCTAssertEqual(ConnectionGroups.group(sessions, by: .database).map(\.key), ["postgres"])

        let limit = try await backend.metricSample().maxConnections
        XCTAssertEqual(limit, 100)
        let notes = ConnectionGroups.findings(byUser, totals: ConnectionGroups.totals(sessions), limit: limit)
        XCTAssertEqual(notes.first, "6 of 100 connections in use (6 %), 94 free.")
        await release.open()
    }

    func testAUserWithoutMonitoringRightsSeesOnlyItsOwnSessionsAndTheAppSaysSo() async throws {
        let release = Gate()
        let t = hold(user: "conn_a", app: "billing", setup: ["SELECT pg_sleep(30)"], then: release)
        defer { Task { await release.open() }; t.cancel() }
        let observer = DirectBackend(db: try server(user: "conn_b"), password: "x")
        let admin = DirectBackend(db: try server(), password: "x")
        var adminSees: [DBSession] = []
        for _ in 0 ..< 40 where adminSees.isEmpty {
            try await Task.sleep(nanoseconds: 250_000_000)
            adminSees = try await admin.sessions(minSeconds: 0).filter { $0.user == "conn_a" }
        }
        XCTAssertEqual(adminSees.count, 1, "a superuser sees the session")
        let observerSees = try await observer.sessions(minSeconds: 0)
        XCTAssertFalse(observerSees.contains { $0.user == "conn_a" }, "PostgreSQL blanks other users' rows for a plain user, so they are not listed")
        let visibleToObserver = await observer.seesAllSessions(), visibleToAdmin = await admin.seesAllSessions()
        XCTAssertFalse(visibleToObserver, "so the screen has to say that it sees only its own")
        XCTAssertTrue(visibleToAdmin)
        await release.open()
    }
}

private actor Gate {
    private var isOpen = false
    func open() { isOpen = true }
    func wait(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !isOpen && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}
