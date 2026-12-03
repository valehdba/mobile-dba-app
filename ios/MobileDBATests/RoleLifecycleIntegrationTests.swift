import XCTest
import PostgresNIO
@testable import MobileDBA

/// F46 against a real PostgreSQL (TEST_RUNNER_HOLD_ADMIN=1, ADMIN_PORT; superuser `postgres` / `adminpw`): run on PostgreSQL 15 and 17.
final class RoleLifecycleIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database() throws -> DirectDatabase {
        guard env["HOLD_ADMIN"] != nil, let port = env["ADMIN_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_ADMIN / ADMIN_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "life"; d.allowAdmin = true
        return d
    }
    private var backend: DirectBackend { get throws { DirectBackend(db: try database(), password: "adminpw") } }
    private func exec(_ sql: String) async throws {
        try await PostgresDirect.withConnection(try database(), password: "adminpw") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func scalar(_ sql: String) async throws -> String? {
        try await PostgresDirect.withConnection(try database(), password: "adminpw") { conn in
            try await PostgresDirect.rows(conn, "SELECT (\(sql))::text AS v").first.flatMap { try? $0["v"].decode(String?.self) } ?? nil
        }
    }
    private func clean() async throws {
        try await exec("DROP SCHEMA IF EXISTS lf CASCADE")
        for r in ["lf_reader", "lf_owner", "lf_gone"] { try? await exec("DROP OWNED BY \(r)"); try? await exec("DROP ROLE IF EXISTS \(r)") }
    }
    override func setUp() async throws {
        _ = try database(); try await clean()
        try await exec("CREATE SCHEMA lf")
        try await exec("CREATE ROLE lf_reader LOGIN PASSWORD 'x'")
        try await exec("CREATE ROLE lf_owner LOGIN PASSWORD 'x'")
        try await exec("CREATE ROLE lf_gone LOGIN PASSWORD 'x'")
    }
    override func tearDown() async throws { if env["HOLD_ADMIN"] != nil { try await clean() } }

    @discardableResult private func apply(_ c: RoleChange, dry: Bool = false) async throws -> RoleOutcome {
        let b = try backend
        let cat = try await b.roleCatalog()
        var deps: PGRoleDependencies?
        if case .dropUser = c { deps = try await b.roleDependencies(c.subject) }
        switch RoleAdmin.plan(c, catalog: cat, dependencies: deps) {
        case let .success(p): return try await b.applyRoleChange(p, dryRun: dry)
        case let .failure(.why(w)): throw BackendError.invalid("refused: \(w)")
        }
    }

    func testADefaultMakesFutureTablesReadableAndLeavesExistingOnesAlone() async throws {
        try await exec("CREATE TABLE lf.before (a int)")
        let out = try await apply(.defaultGrant([.select], inSchema: "lf", owner: "postgres", to: "lf_reader"))
        XCTAssertTrue(out.checks.allSatisfy(\.met), out.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        try await exec("CREATE TABLE lf.after (a int)")
        let v56592 = try await scalar("has_table_privilege('lf_reader', 'lf.after', 'SELECT')"); XCTAssertEqual(v56592, "true")
        let v42935 = try await scalar("has_table_privilege('lf_reader', 'lf.before', 'SELECT')"); XCTAssertEqual(v42935, "false", "existing tables are not touched")
        let v49154 = try await scalar("has_table_privilege('lf_reader', 'lf.after', 'INSERT')"); XCTAssertEqual(v49154, "false")
        // and back
        let back = try await apply(.defaultRevoke([.select], inSchema: "lf", owner: "postgres", from: "lf_reader"))
        XCTAssertTrue(back.checks.allSatisfy(\.met), back.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        try await exec("CREATE TABLE lf.later (a int)")
        let v79940 = try await scalar("has_table_privilege('lf_reader', 'lf.later', 'SELECT')"); XCTAssertEqual(v79940, "false")
    }

    func testADryRunOfADefaultChangesNothing() async throws {
        let out = try await apply(.defaultGrant([.select], inSchema: "lf", owner: "postgres", to: "lf_reader"), dry: true)
        XCTAssertTrue(out.dryRun && out.checks.allSatisfy(\.met))
        let v56247 = try await scalar("SELECT count(*) FROM pg_default_acl d JOIN pg_namespace n ON n.oid = d.defaclnamespace WHERE n.nspname = 'lf'"); XCTAssertEqual(v56247, "0")
    }

    func testACleanUserIsDroppedAndOneThatOwnsATableIsNot() async throws {
        let out = try await apply(.dropUser(role: "lf_gone"))
        XCTAssertTrue(out.checks.allSatisfy(\.met))
        let v17967 = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'lf_gone'"); XCTAssertEqual(v17967, "0")

        try await exec("CREATE TABLE lf.mine (a int)"); try await exec("ALTER TABLE lf.mine OWNER TO lf_owner")
        do { try await apply(.dropUser(role: "lf_owner")); XCTFail("must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("owns"), error.localizedDescription); XCTAssertTrue(error.localizedDescription.contains("lf.mine"), error.localizedDescription) }
        let v97849 = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'lf_owner'"); XCTAssertEqual(v97849, "1")
        let v19316 = try await scalar("SELECT count(*) FROM lf.mine"); XCTAssertEqual(v19316, "0", "the table is still there")
    }

    func testAUserWithAPrivilegeIsRefusedUntilItIsRevoked() async throws {
        try await exec("CREATE TABLE lf.t (a int)"); try await exec("GRANT SELECT ON lf.t TO lf_reader")
        do { try await apply(.dropUser(role: "lf_reader")); XCTFail("must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("privileges"), error.localizedDescription) }
        try await exec("REVOKE SELECT ON lf.t FROM lf_reader")
        try await apply(.dropUser(role: "lf_reader"))
        let v32808 = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'lf_reader'"); XCTAssertEqual(v32808, "0")
    }

    func testAUserWithAnOpenSessionIsRefused() async throws {
        var d = try database(); d.username = "lf_gone"
        try await PostgresDirect.withConnection(d, password: "x") { _ in
            do { try await self.apply(.dropUser(role: "lf_gone")); XCTFail("must be refused") }
            catch { XCTAssertTrue(error.localizedDescription.contains("open session"), error.localizedDescription) }
        }
    }

    /// A user that is not a superuser cannot read pg_shdepend: what a user owns is then counted from the catalogs.
    func testADependencyCheckWorksWithoutSuperuserRights() async throws {
        let n = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'lf_dba'")
        if n == "0" { try await exec("CREATE ROLE lf_dba LOGIN CREATEROLE PASSWORD 'dbapw'") }
        defer { Task { try? await self.exec("DROP ROLE IF EXISTS lf_dba") } }
        try await exec("CREATE TABLE lf.mine (a int)"); try await exec("ALTER TABLE lf.mine OWNER TO lf_owner")
        var d = try database(); d.username = "lf_dba"
        let deps = try await DirectBackend(db: d, password: "dbapw").roleDependencies("lf_owner")
        XCTAssertEqual(deps.owned, 1); XCTAssertEqual(deps.ownedSamples, ["lf.mine"])
        try await exec("DROP ROLE lf_dba")
    }

    func testTheDropIsInTheChangeLog() async throws {
        try await apply(.dropUser(role: "lf_gone"))
        let entries = ChangeLogStore.shared.entries
        XCTAssertTrue(entries.contains { $0.title == "Drop user lf_gone" && $0.kind == .users })
    }
}
