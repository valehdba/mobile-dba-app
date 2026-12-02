import XCTest
import PostgresNIO
@testable import MobileDBA

/// F30 against a real PostgreSQL that uses SCRAM logins (TEST_RUNNER_HOLD_ADMIN=1, ADMIN_PORT, ADMIN_LOG = the server log, which logs every statement).
/// Superuser `postgres` / `adminpw`; a second user `creator` (CREATEROLE only, not a superuser) / `creatorpw`. Everything made here is removed afterwards.
final class RoleAdminIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private let adminPassword = "adminpw", creatorPassword = "creatorpw"

    private func server(user: String, password: String) throws -> (DirectDatabase, String) {
        guard env["HOLD_ADMIN"] != nil, let port = env["ADMIN_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_ADMIN / ADMIN_PORT not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = "127.0.0.1"; db.port = port; db.database = "postgres"; db.username = user; db.name = "admin"; db.allowAdmin = true
        return (db, password)
    }
    private func admin() throws -> (DirectDatabase, String) { try server(user: "postgres", password: adminPassword) }

    private func exec(_ sql: String) async throws {
        let (db, pw) = try admin()
        do { try await PostgresDirect.withConnection(db, password: pw) { conn in _ = try await PostgresDirect.rows(conn, sql) } }
        catch { throw BackendError.invalid("\(DirectErrors.describe(error))  [\(sql)]") }
    }
    private func scalar(_ sql: String) async throws -> String? {
        let (db, pw) = try admin()
        return try await PostgresDirect.withConnection(db, password: pw) { conn in
            try await PostgresDirect.rows(conn, "SELECT (\(sql))::text AS v").first.flatMap { try? $0["v"].decode(String?.self) } ?? nil
        }
    }

    override func setUp() async throws {
        _ = try admin()
        try await cleanUp()
        try await exec("CREATE SCHEMA adm")
        try await exec("CREATE TABLE adm.t1 (a int)")
        try await exec("CREATE TABLE adm.t2 (a int)")
        try await exec("CREATE TABLE adm_victim (a int)")
        try await exec("INSERT INTO adm_victim VALUES (1)")
        if try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'creator'") == "0" {
            try await exec("CREATE ROLE creator LOGIN CREATEROLE PASSWORD 'creatorpw'")
        }
    }
    override func tearDown() async throws { if env["HOLD_ADMIN"] != nil { try await cleanUp() } }

    private func cleanUp() async throws {
        let names = try await scalar("SELECT coalesce(string_agg(quote_ident(rolname), ','), '') FROM pg_roles WHERE rolname LIKE 'adm\\_%' OR rolname LIKE 'we%ird%'") ?? ""
        for n in names.split(separator: ",") {
            try await exec("DROP OWNED BY \(n)")
            try await exec("DROP ROLE \(n)")
        }
        try await exec("DROP SCHEMA IF EXISTS adm CASCADE")
        try await exec("DROP TABLE IF EXISTS adm_victim")
    }

    /// Reads the catalog, plans the change, applies it: the same path as the screens.
    @discardableResult
    private func apply(_ change: RoleChange, password: String? = nil, dry: Bool = false, as user: (DirectDatabase, String)? = nil) async throws -> RoleOutcome {
        let (db, pw) = try user ?? admin()
        let backend = DirectBackend(db: db, password: pw)
        let catalog = try await backend.roleCatalog()
        switch RoleAdmin.plan(change, catalog: catalog, password: password) {
        case let .success(plan): return try await backend.applyRoleChange(plan, dryRun: dry)
        case let .failure(.why(w)): throw BackendError.invalid("refused: \(w)")
        }
    }

    // MARK: a user created on the phone can log in with the password typed on the phone

    func testANewUserLogsInWithItsPasswordAndHasNoSpecialRights() async throws {
        let pw = RoleAdmin.generatePassword()
        let until = Date().addingTimeInterval(86_400 * 30)
        let outcome = try await apply(.createUser(name: "adm_carol", login: true, connectionLimit: 3, validUntil: until, memberOf: ["pg_monitor"]), password: pw)
        XCTAssertTrue(outcome.checks.allSatisfy(\.met), outcome.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        XCTAssertEqual(outcome.checks.count, 2)

        // really logs in (SCRAM), and a wrong password does not
        var carol = try admin().0; carol.username = "adm_carol"
        let who = try await PostgresDirect.withConnection(carol, password: pw) { conn in
            try await PostgresDirect.rows(conn, "SELECT current_user::text AS u, pg_has_role(current_user, 'pg_monitor', 'MEMBER') AS m").first!
        }
        XCTAssertEqual(try who["u"].decode(String.self), "adm_carol")
        XCTAssertTrue(try who["m"].decode(Bool.self))
        do { _ = try await PostgresDirect.withConnection(carol, password: pw + "x") { _ in 1 }; XCTFail("a wrong password must be refused") } catch {}

        // no special attributes; what was asked for was applied
        let (db, apw) = try admin()
        let cat = try await DirectBackend(db: db, password: apw).roleCatalog()
        let r = try XCTUnwrap(cat.roles.first { $0.name == "adm_carol" })
        XCTAssertTrue(r.canLogin); XCTAssertFalse(r.superuser); XCTAssertFalse(r.createDb); XCTAssertFalse(r.createRole)
        XCTAssertFalse(r.replication); XCTAssertFalse(r.bypassRLS)
        XCTAssertEqual(r.connectionLimit, 3)
        XCTAssertEqual(r.validUntil?.timeIntervalSince1970 ?? 0, until.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(r.memberOf, ["pg_monitor"])
    }

    func testTheClearTextPasswordIsNeverOnTheServerOrInItsLog() async throws {
        let pw = "UniqueSecret" + RoleAdmin.generatePassword(length: 12)
        try await apply(.createUser(name: "adm_dave", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: pw)
        let stored = try await scalar("SELECT rolpassword FROM pg_authid WHERE rolname = 'adm_dave'") ?? ""
        XCTAssertTrue(stored.hasPrefix("SCRAM-SHA-256$"), "stored as a SCRAM verifier")
        XCTAssertFalse(stored.contains(pw))
        try await apply(.setPassword(role: "adm_dave"), password: pw + "2")
        let log = try String(contentsOfFile: try XCTUnwrap(env["ADMIN_LOG"]), encoding: .utf8)
        XCTAssertTrue(log.contains("CREATE ROLE \"adm_dave\""), "the log really records statements, so the next check means something")
        XCTAssertFalse(log.contains(pw), "the clear text password is in no log line")
        XCTAssertTrue(log.contains("ALTER ROLE \"adm_dave\" PASSWORD 'SCRAM-SHA-256$"), "what the log has is the verifier")
    }

    // MARK: grant and revoke, and the read-back

    func testGrantAndRevokeOnTablesSchemaAndDatabase() async throws {
        try await apply(.createUser(name: "adm_erin", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: RoleAdmin.generatePassword())
        func yes(_ sql: String) async throws -> Bool { try await scalar(sql) == "true" }

        var o = try await apply(.grant([.usage], on: .schema("adm"), to: "adm_erin"))
        XCTAssertTrue(o.checks.allSatisfy(\.met))
        o = try await apply(.grant([.select, .insert], on: .tablesInSchema("adm"), to: "adm_erin"))
        XCTAssertTrue(o.checks.allSatisfy(\.met), o.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        XCTAssertEqual(o.checks.first?.total, 2)
        let selectT1 = try await yes("has_table_privilege('adm_erin', 'adm.t1', 'SELECT')"), selectT2 = try await yes("has_table_privilege('adm_erin', 'adm.t2', 'SELECT')")
        let insertT1 = try await yes("has_table_privilege('adm_erin', 'adm.t1', 'INSERT')"), updateT1 = try await yes("has_table_privilege('adm_erin', 'adm.t1', 'UPDATE')")
        XCTAssertTrue(selectT1); XCTAssertTrue(selectT2); XCTAssertTrue(insertT1)
        XCTAssertFalse(updateT1, "only what was asked for")
        let victimSelect = try await yes("has_table_privilege('adm_erin', 'adm_victim', 'SELECT')")
        XCTAssertFalse(victimSelect, "other schemas are untouched")

        o = try await apply(.revoke([.insert], on: .tablesInSchema("adm"), from: "adm_erin"))
        XCTAssertTrue(o.checks.allSatisfy(\.met))
        let insertAfter = try await yes("has_table_privilege('adm_erin', 'adm.t1', 'INSERT')"), selectAfter = try await yes("has_table_privilege('adm_erin', 'adm.t1', 'SELECT')")
        XCTAssertFalse(insertAfter); XCTAssertTrue(selectAfter)

        // CONNECT comes to every role through PUBLIC: revoking it from the user cannot work, and the result says so
        o = try await apply(.revoke([.connect], on: .database, from: "adm_erin"))
        XCTAssertFalse(o.checks[0].met, "still allowed through PUBLIC")
        XCTAssertTrue(RoleAdmin.describe(o.checks[0]).contains("Still true (through PUBLIC or another role)"), RoleAdmin.describe(o.checks[0]))
        // once PUBLIC no longer has it, a direct grant and revoke are visible
        try await exec("REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
        defer { Task { try? await self.exec("GRANT CONNECT ON DATABASE postgres TO PUBLIC") } }
        o = try await apply(.grant([.connect], on: .database, to: "adm_erin"))
        XCTAssertTrue(o.checks[0].met)
        o = try await apply(.revoke([.connect], on: .database, from: "adm_erin"))
        XCTAssertTrue(o.checks[0].met, "now the revoke is the whole story")
        try await exec("GRANT CONNECT ON DATABASE postgres TO PUBLIC")
    }

    func testMembershipAndTheLoginSwitch() async throws {
        try await apply(.createUser(name: "adm_group", login: false, connectionLimit: nil, validUntil: nil, memberOf: []))
        try await apply(.createUser(name: "adm_fay", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: RoleAdmin.generatePassword())
        var o = try await apply(.grantRole("adm_group", to: "adm_fay"))
        XCTAssertTrue(o.checks[0].met)
        let member = try await scalar("pg_has_role('adm_fay', 'adm_group', 'MEMBER')")
        XCTAssertEqual(member, "true")
        o = try await apply(.revokeRole("adm_group", from: "adm_fay"))
        XCTAssertTrue(o.checks[0].met)
        let notMember = try await scalar("pg_has_role('adm_fay', 'adm_group', 'MEMBER')")
        XCTAssertEqual(notMember, "false")
        o = try await apply(.setLogin(role: "adm_fay", allowed: false))
        XCTAssertTrue(o.checks[0].met)
        let canLogin = try await scalar("SELECT rolcanlogin FROM pg_roles WHERE rolname = 'adm_fay'")
        XCTAssertEqual(canLogin, "false")
        _ = try await apply(.setLogin(role: "adm_fay", allowed: true))
    }

    func testRolesAreRefusedThatCouldBecomeSuperusers() async throws {
        try await exec("CREATE ROLE adm_boss SUPERUSER")
        try await exec("CREATE ROLE adm_hr CREATEROLE")
        try await apply(.createUser(name: "adm_gil", login: false, connectionLimit: nil, validUntil: nil, memberOf: []))
        for role in ["adm_boss", "adm_hr", "pg_execute_server_program"] {
            do { try await apply(.grantRole(role, to: "adm_gil")); XCTFail("\(role) must not be handed out") } catch { XCTAssertTrue("\(error)".contains("refused") || "\(error)".contains("not handed out"), "\(error)") }
        }
        let n = try await scalar("pg_has_role('adm_gil', 'adm_boss', 'MEMBER')")
        XCTAssertEqual(n, "false")
        do { try await apply(.setPassword(role: "adm_boss"), password: "a long password 1"); XCTFail("a superuser is not changed") } catch {}
        do { try await apply(.setPassword(role: "postgres"), password: "a long password 1"); XCTFail("not the user the phone connects as") } catch {}
    }

    // MARK: dry run, atomicity, hostile names

    func testADryRunChangesNothingButStillTellsWhatWouldBeTrue() async throws {
        let o = try await apply(.createUser(name: "adm_hal", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: RoleAdmin.generatePassword(), dry: true)
        XCTAssertTrue(o.dryRun); XCTAssertTrue(o.checks.allSatisfy(\.met), "inside the transaction the user existed and could log in")
        let exists = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'adm_hal'")
        XCTAssertEqual(exists, "0", "and it was rolled back")
    }

    func testAChangeIsAllOrNothing() async throws {
        let (db, pw) = try admin()
        let statements = [RoleStatement(display: "CREATE ROLE adm_half", sql: "CREATE ROLE adm_half NOLOGIN"),
                          RoleStatement(display: "GRANT ghost TO adm_half", sql: "GRANT adm_no_such_role TO adm_half")]
        do {
            _ = try await DirectBackend(db: db, password: pw).applyRoleChange(RolePlan(title: "t", confirmWord: "x", statements: statements, checks: [], warnings: []), dryRun: false)
            XCTFail("the second statement fails")
        } catch {
            XCTAssertTrue("\(error)".contains("Nothing was changed"), "\(error)")
            XCTAssertTrue("\(error)".contains("GRANT ghost TO adm_half"), "the message names the statement that failed")
        }
        let exists = try await scalar("SELECT count(*) FROM pg_roles WHERE rolname = 'adm_half'")
        XCTAssertEqual(exists, "0", "the first statement was rolled back with it")
    }

    func testAHostileExistingRoleNameCannotBreakOutOfItsQuotes() async throws {
        try await exec("CREATE ROLE \"we\"\"ird'; DROP TABLE adm_victim;--\" NOLOGIN")
        let o = try await apply(.grant([.select], on: .tablesInSchema("adm"), to: "we\"ird'; DROP TABLE adm_victim;--"))
        XCTAssertTrue(o.checks.allSatisfy(\.met), o.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        let victim = try await scalar("SELECT count(*) FROM adm_victim")
        XCTAssertEqual(victim, "1", "the table is still there")
        let granted = try await scalar("has_table_privilege('we\"ird''; DROP TABLE adm_victim;--', 'adm.t1', 'SELECT')")
        XCTAssertEqual(granted, "true")
    }

    // MARK: what a role can do, as the screen reads it

    func testTheAccessReportMatchesTheServer() async throws {
        try await apply(.createUser(name: "adm_ivy", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: RoleAdmin.generatePassword())
        try await apply(.grant([.usage], on: .schema("adm"), to: "adm_ivy"))
        try await apply(.grant([.select], on: .tablesInSchema("adm"), to: "adm_ivy"))
        try await exec("GRANT UPDATE ON adm.t1 TO adm_ivy")
        let (db, pw) = try admin()
        let a = try await DirectBackend(db: db, password: pw).roleAccess("adm_ivy")
        XCTAssertEqual(a.role.name, "adm_ivy")
        XCTAssertTrue(a.connect)               // through PUBLIC
        let s = try XCTUnwrap(a.schemas.first { $0.schema == "adm" })
        XCTAssertTrue(s.usage); XCTAssertFalse(s.create)
        XCTAssertEqual(s.tables, 2); XCTAssertEqual(s.canSelect, 2); XCTAssertEqual(s.canUpdate, 1); XCTAssertEqual(s.canInsert, 0); XCTAssertEqual(s.canDelete, 0)
        let pub = try XCTUnwrap(a.schemas.first { $0.schema == "public" })
        XCTAssertEqual(pub.canSelect, 0, "no access to other tables")
    }

    // MARK: with the rights a real administrator has: CREATEROLE but not superuser

    func testAUserWhoMayOnlyManageUsersCanCreateOnesButCannotGiveWhatItDoesNotHave() async throws {
        let creator = try server(user: "creator", password: creatorPassword)
        let o = try await apply(.createUser(name: "adm_jon", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: RoleAdmin.generatePassword(), as: creator)
        XCTAssertTrue(o.checks.allSatisfy(\.met), "CREATEROLE is enough to create a user")
        // no right to the schema at all: the server refuses, the whole change is refused, and the phone says why
        do { try await apply(.grant([.usage], on: .schema("adm"), to: "adm_jon"), as: creator); XCTFail("creator may not grant on a schema it has no rights to") }
        catch { XCTAssertTrue("\(error)".contains("permission denied"), "\(error)"); XCTAssertTrue("\(error)".contains("Nothing was changed"), "\(error)") }
        // usage on the schema but no rights on its tables: the server refuses that too, and nothing is half done
        try await exec("GRANT USAGE ON SCHEMA adm TO creator")
        do { try await apply(.grant([.select], on: .tablesInSchema("adm"), to: "adm_jon"), as: creator); XCTFail("no rights on the tables") }
        catch { XCTAssertTrue("\(error)".contains("permission denied for table"), "\(error)"); XCTAssertTrue("\(error)".contains("Nothing was changed"), "\(error)") }
        // a revoke by someone who did not make the grant either fails or does nothing: in both cases the privilege is still there, and the screen says so
        try await exec("GRANT SELECT ON ALL TABLES IN SCHEMA adm TO adm_jon")
        do {
            let r = try await apply(.revoke([.select], on: .tablesInSchema("adm"), from: "adm_jon"), as: creator)
            XCTAssertFalse(r.checks[0].met, "the revoke did not take effect, and the result says so")
        } catch { XCTAssertTrue("\(error)".contains("Nothing was changed"), "\(error)") }
        let still = try await scalar("has_table_privilege('adm_jon', 'adm.t1', 'SELECT')")
        XCTAssertEqual(still, "true", "a user who may not revoke it cannot revoke it")
        // and it is the connecting user: never changeable from this phone
        do { try await apply(.setLogin(role: "creator", allowed: false), as: creator); XCTFail("itself") } catch {}
    }

    // MARK: the gate

    func testTheBackendRefusesWhenTheSwitchIsOffOrTheDatabaseIsOracle() async throws {
        var (db, pw) = try admin()
        db.allowAdmin = false
        do { _ = try await DirectBackend(db: db, password: pw).roleCatalog(); XCTFail("switched off") } catch { XCTAssertTrue("\(error)".contains("switched off"), "\(error)") }
        db.allowAdmin = true; db.kind = .oracle
        do { _ = try await DirectBackend(db: db, password: pw).roleCatalog(); XCTFail("Oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}
