import XCTest
import PostgresNIO
@testable import MobileDBA

/// F32 against a real PostgreSQL (TEST_RUNNER_HOLD_CHANGELOG=1, CHANGELOG_PORT; trust authentication): real changes are recorded by the backend,
/// refused or dry ones are not, and no secret reaches the log or its file.
final class ChangeLogIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database(kill: Bool = true, admin: Bool = true) throws -> DirectDatabase {
        guard env["HOLD_CHANGELOG"] != nil, let port = env["CHANGELOG_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_CHANGELOG / CHANGELOG_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "Log PG"
        d.allowKill = kill; d.allowAdmin = admin
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }

    override func setUp() async throws {
        _ = try database()
        ChangeLogStore.shared.clear()
    }
    override func tearDown() async throws {
        if env["HOLD_CHANGELOG"] != nil {
            for r in ["cl_alice", "cl_half"] { try? await exec("DROP ROLE IF EXISTS \(r)") }
            ChangeLogStore.shared.clear()
        }
    }

    func testEndingASessionIsRecordedWithoutTheQueryText() async throws {
        let d = try database()
        let backend = DirectBackend(db: d, password: "x")
        // a session that stays busy with a query we can recognise
        let busy = Task { try? await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, "SELECT pg_sleep(60) /* cl_marker_secret_literal */") } }
        defer { busy.cancel() }
        var pid: String?
        for _ in 0 ..< 40 where pid == nil {
            try await Task.sleep(nanoseconds: 250_000_000)
            pid = try await backend.sessions(minSeconds: 0).first { ($0.query ?? "").contains("cl_marker_secret_literal") }?.id
        }
        let session = try XCTUnwrap(pid, "the busy session did not show up")

        let dry = try await backend.kill(sessionID: session, mode: .terminate, dryRun: true)
        XCTAssertTrue(dry.dryRun)
        XCTAssertEqual(ChangeLogStore.shared.count, 0, "a dry run changes nothing and is not recorded")

        _ = try await backend.kill(sessionID: session, mode: .terminate, dryRun: false)
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(ChangeLogStore.shared.count, 1)
        XCTAssertEqual(e.kind, .session); XCTAssertEqual(e.outcome, .done)
        XCTAssertEqual(e.databaseName, "Log PG"); XCTAssertEqual(e.databaseID, d.id)
        XCTAssertEqual(e.title, "End session \(session) (user postgres)")
        XCTAssertEqual(e.sql, ["SELECT pg_terminate_backend(\(session));"])
        XCTAssertEqual(e.detail, "pg_terminate_backend(\(session)) -> true")
        XCTAssertFalse(e.text.contains("cl_marker_secret_literal"), "the text of the query is never recorded")
        XCTAssertLessThan(abs(e.time.timeIntervalSinceNow), 30)
    }

    func testARefusedKillIsNotAnAttemptOnTheDatabase() async throws {
        let d = try database(kill: false)
        do { _ = try await DirectBackend(db: d, password: "x").kill(sessionID: "1", mode: .terminate, dryRun: false); XCTFail("switched off") } catch {}
        XCTAssertEqual(ChangeLogStore.shared.count, 0)
        let on = try database()
        do { _ = try await DirectBackend(db: on, password: "x").kill(sessionID: "999999", mode: .terminate, dryRun: false); XCTFail("no such session") } catch {}
        XCTAssertEqual(ChangeLogStore.shared.count, 0, "a session that was already gone was never sent to the server")
    }

    func testAUserChangeIsRecordedAsShownAndNeverWithThePassword() async throws {
        let d = try database()
        let backend = DirectBackend(db: d, password: "x")
        let password = "TopSecret" + RoleAdmin.generatePassword(length: 14)
        let catalog = try await backend.roleCatalog()
        guard case let .success(plan) = RoleAdmin.plan(.createUser(name: "cl_alice", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), catalog: catalog, password: password)
        else { return XCTFail("plan refused") }

        _ = try await backend.applyRoleChange(plan, dryRun: true)
        XCTAssertEqual(ChangeLogStore.shared.count, 0, "a dry run is not recorded")

        _ = try await backend.applyRoleChange(plan, dryRun: false)
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(e.kind, .users); XCTAssertEqual(e.outcome, .done)
        XCTAssertEqual(e.title, "Create user cl_alice")
        XCTAssertEqual(e.sql, ["CREATE ROLE \"cl_alice\" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '********';"])
        XCTAssertEqual(e.detail, "Done. Everything asked for is true afterwards.")
        // not in the entry, and not in the file the log keeps
        for needle in [password, "SCRAM-SHA-256"] { XCTAssertFalse(e.text.contains(needle), "\(needle) must not be in the entry") }
        try await Task.sleep(nanoseconds: 500_000_000)
        let file = try String(contentsOf: try XCTUnwrap(ChangeLogStore.defaultURL()), encoding: .utf8)
        XCTAssertTrue(file.contains("cl_alice"))
        for needle in [password, "SCRAM-SHA-256"] { XCTAssertFalse(file.contains(needle), "\(needle) must not be in the file") }
    }

    func testAChangeThatFailedOnTheServerIsRecordedAsFailed() async throws {
        let d = try database()
        let plan = RolePlan(title: "Create user cl_half", confirmWord: "cl_half",
                            statements: [RoleStatement(display: "CREATE ROLE \"cl_half\" NOLOGIN", sql: "CREATE ROLE cl_half NOLOGIN"),
                                         RoleStatement(display: "GRANT ghost TO cl_half", sql: "GRANT cl_no_such_role TO cl_half")], checks: [], warnings: [])
        do { _ = try await DirectBackend(db: d, password: "x").applyRoleChange(plan, dryRun: false); XCTFail("the second statement fails") } catch {}
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(e.outcome, .failed)
        XCTAssertTrue(e.detail?.contains("Nothing was changed") == true, e.detail ?? "nil")
        XCTAssertEqual(e.sql.count, 2)
    }

    func testAMixOfChangesFiltersByKindAndDatabase() async throws {
        let d = try database()
        let backend = DirectBackend(db: d, password: "x")
        let catalog = try await backend.roleCatalog()
        guard case let .success(plan) = RoleAdmin.plan(.createUser(name: "cl_alice", login: false, connectionLimit: nil, validUntil: nil, memberOf: []), catalog: catalog)
        else { return XCTFail("plan refused") }
        _ = try await backend.applyRoleChange(plan, dryRun: false)
        let all = ChangeLogStore.shared.entries
        XCTAssertEqual(ChangeLogFilter.apply(all, database: d.id, kind: .users).count, 1)
        XCTAssertTrue(ChangeLogFilter.apply(all, database: d.id, kind: .session).isEmpty)
        XCTAssertTrue(ChangeLogFilter.apply(all, database: UUID(), kind: nil).isEmpty)
    }
}
