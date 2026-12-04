import XCTest
import OracleNIO
@testable import MobileDBA

/// F83: the rules and the SQL builders (pure), then a real Oracle (TEST_RUNNER_HOLD_ORAADMIN=1 and DIRECT_ORA_HOST / PORT / SERVICE / USER / PASSWORD of a DBA such as SYSTEM).
final class OracleUserAdminTests: XCTestCase {
    private func user(_ n: String, status: String = "OPEN", maintained: Bool = false, privileged: Bool = false) -> OraUser {
        OraUser(name: n, status: status, profile: "DEFAULT", defaultTablespace: "USERS", authentication: "PASSWORD", created: nil, expiry: nil, lastLogin: nil, maintained: maintained, privileged: privileged)
    }
    private var catalog: OraUserCatalog {
        OraUserCatalog(me: "ADMIN1", service: "FREEPDB1",
                       users: [user("ADMIN1", privileged: true), user("SYS", maintained: true), user("APP", status: "OPEN"), user("OLD", status: "LOCKED"), user("BOSS", privileged: true), user("SCOTT")],
                       roles: [OraRole(name: "CONNECT", maintained: true), OraRole(name: "DBA", maintained: true, privileged: true), OraRole(name: "RESOURCE", maintained: true),
                               OraRole(name: "DATAPUMP_EXP_FULL_DATABASE", maintained: true, privileged: true), OraRole(name: "APP_READ", maintained: false), OraRole(name: "APP_ADMIN", maintained: false, privileged: true)],
                       tablespaces: ["USERS", "DATA1"], profiles: ["DEFAULT", "APP_PROFILE"])
    }
    private func plan(_ c: OraChange, password: String? = nil) -> Result<RolePlan, OracleUserAdmin.Refusal> { OracleUserAdmin.plan(c, catalog: catalog, password: password) }
    private func why(_ r: Result<RolePlan, OracleUserAdmin.Refusal>) -> String { if case let .failure(.why(t)) = r { return t }; return "" }

    // MARK: names and passwords

    func testNamesAreCheckedAndStoredInCapitals() {
        XCTAssertNil(OracleUserAdmin.nameProblem("app_user")); XCTAssertNil(OracleUserAdmin.nameProblem("A$#_1"))
        XCTAssertEqual(OracleUserAdmin.normalizedName(" app_user "), "APP_USER")
        for bad in ["", "1abc", "a b", "a\"b", "a;drop", "émile", String(repeating: "A", count: 31), "sys", "PUBLIC", "ORA_X", "c##x"] {
            XCTAssertNotNil(OracleUserAdmin.nameProblem(bad), bad)
        }
    }
    func testPasswords() {
        XCTAssertNil(OracleUserAdmin.passwordProblem("Abcdefgh1234"))
        XCTAssertNotNil(OracleUserAdmin.passwordProblem("short")); XCTAssertNotNil(OracleUserAdmin.passwordProblem("has\"quote12345"))
        XCTAssertNotNil(OracleUserAdmin.passwordProblem("üñíçødé-password")); XCTAssertNotNil(OracleUserAdmin.passwordProblem(" leading12345"))
        XCTAssertNotNil(OracleUserAdmin.passwordProblem(String(repeating: "a", count: 129)))
        XCTAssertNil(OracleUserAdmin.passwordProblem(RoleAdmin.generatePassword()), "a generated password is always acceptable")
    }

    // MARK: power

    func testPowerPrivileges() {
        for p in ["CREATE USER", "ALTER USER", "DROP USER", "BECOME USER", "SELECT ANY TABLE", "CREATE ANY TABLE", "GRANT ANY ROLE", "GRANT ANY PRIVILEGE", "ALTER SYSTEM", "ALTER DATABASE",
                  "SYSDBA", "AUDIT SYSTEM", "ADMINISTER DATABASE TRIGGER", "EXEMPT ACCESS POLICY", "UNLIMITED TABLESPACE", "CREATE ROLE", "RESTRICTED SESSION", "EXECUTE ANY PROCEDURE"] {
            XCTAssertTrue(OracleUserAdmin.isPowerPrivilege(p), p)
        }
        for p in OraSystemPrivilege.allCases.map(\.rawValue) + ["CREATE JOB", "CREATE SESSION", "SELECT"] { XCTAssertFalse(OracleUserAdmin.isPowerPrivilege(p), p) }
    }
    func testPowerIsFoundThroughRolesAnyNumberOfStepsAwayAndCyclesAreSafe() {
        let users = [OraUser(name: "U1", status: "OPEN", profile: "DEFAULT", defaultTablespace: nil, authentication: "PASSWORD", created: nil, expiry: nil, lastLogin: nil, maintained: false),
                     OraUser(name: "U2", status: "OPEN", profile: "DEFAULT", defaultTablespace: nil, authentication: "PASSWORD", created: nil, expiry: nil, lastLogin: nil, maintained: false),
                     OraUser(name: "U3", status: "OPEN", profile: "DEFAULT", defaultTablespace: nil, authentication: "PASSWORD", created: nil, expiry: nil, lastLogin: nil, maintained: false)]
        let roles = [OraRole(name: "R1", maintained: false), OraRole(name: "R2", maintained: false), OraRole(name: "R3", maintained: false), OraRole(name: "CONNECT", maintained: true), OraRole(name: "DBA", maintained: true)]
        let marked = OracleUserAdmin.markPrivileged(users: users, roles: roles,
            roleGrants: ["U1": ["R1"], "R1": ["R2"], "R2": ["DBA"], "U2": ["CONNECT", "R3"], "R3": ["R3"], "U3": ["R3"]],
            sysGrants: ["U3": ["CREATE USER"]])
        XCTAssertEqual(marked.users.map(\.privileged), [true, false, true], "U1 reaches DBA in three steps, U2 only CONNECT and a self-referencing role, U3 holds CREATE USER")
        XCTAssertEqual(marked.roles.first { $0.name == "R1" }?.privileged, true); XCTAssertEqual(marked.roles.first { $0.name == "R3" }?.privileged, false)
        XCTAssertEqual(marked.roles.first { $0.name == "CONNECT" }?.privileged, false, "CONNECT is on the safe list")
    }

    // MARK: refusals

    func testWhatIsNeverChanged() {
        XCTAssertTrue(why(plan(.setLocked(user: "SYS", locked: true))).contains("account Oracle provides"))
        XCTAssertTrue(why(plan(.setLocked(user: "ADMIN1", locked: true))).contains("phone connects as"))
        XCTAssertTrue(why(plan(.setPassword(user: "BOSS"), password: "Abcdefgh1234")).contains("DBA or a power privilege"))
        XCTAssertTrue(why(plan(.grantSystem([.createTable], to: "NOBODY"))).contains("no user named"))
        XCTAssertTrue(why(plan(.grantRole("CONNECT", to: "SYS"))).contains("Oracle provides"))
    }
    func testWhatIsNeverHandedOut() {
        XCTAssertTrue(why(plan(.grantRole("DBA", to: "APP"))).contains("wide powers"))
        XCTAssertTrue(why(plan(.grantRole("DATAPUMP_EXP_FULL_DATABASE", to: "APP"))).contains("wide powers"))
        XCTAssertTrue(why(plan(.grantRole("APP_ADMIN", to: "APP"))).contains("holds DBA or a power privilege"))
        XCTAssertTrue(why(plan(.grantRole("NO_SUCH", to: "APP"))).contains("no role named"))
        for ok in ["CONNECT", "RESOURCE", "APP_READ"] { if case .failure = plan(.grantRole(ok, to: "APP")) { XCTFail(ok) } }
        let sys = OraObject(owner: "SYS", name: "USER$", type: "TABLE")
        XCTAssertTrue(why(plan(.grantObject([.select], objects: [sys], to: "APP"))).contains("account Oracle provides"))
        XCTAssertTrue(why(plan(.grantObject([.select], objects: [OraObject(owner: "SCOTT", name: "P", type: "PROCEDURE")], to: "APP"))).contains("only tables and views"))
        XCTAssertTrue(why(plan(.grantObject([.select], objects: [], to: "APP"))).contains("at least one table"))
        XCTAssertTrue(why(plan(.grantObject([.select], objects: (0 ..< 201).map { OraObject(owner: "SCOTT", name: "T\($0)", type: "TABLE") }, to: "APP"))).contains("At most"))
        XCTAssertTrue(why(plan(.grantSystem([], to: "APP"))).contains("at least one privilege"))
    }

    // MARK: the SQL

    func testCreateUserHidesThePasswordInThePreviewAndSendsIt() throws {
        let p = try plan(.createUser(name: "new_user", tablespace: "DATA1", quotaMB: 100, profile: "APP_PROFILE"), password: "Abcdefgh1234").get()
        XCTAssertEqual(p.confirmWord, "NEW_USER")
        XCTAssertEqual(p.statements[0].display, #"CREATE USER "NEW_USER" IDENTIFIED BY ******** DEFAULT TABLESPACE "DATA1" QUOTA 100M ON "DATA1" PROFILE "APP_PROFILE""#)
        XCTAssertEqual(p.statements[0].sql, #"CREATE USER "NEW_USER" IDENTIFIED BY "Abcdefgh1234" DEFAULT TABLESPACE "DATA1" QUOTA 100M ON "DATA1" PROFILE "APP_PROFILE""#)
        XCTAssertEqual(p.statements[1].sql, #"GRANT CREATE SESSION TO "NEW_USER""#)
        XCTAssertFalse(p.statements.map(\.display).joined().contains("Abcdefgh1234"))
        XCTAssertEqual(p.checks.count, 2)
        XCTAssertTrue(p.warnings.contains { $0.contains("no rollback") })
    }
    func testCreateUserRefusals() {
        XCTAssertTrue(why(plan(.createUser(name: "APP", tablespace: nil, quotaMB: nil, profile: nil), password: "Abcdefgh1234")).contains("already exists"))
        XCTAssertTrue(why(plan(.createUser(name: "APP_READ", tablespace: nil, quotaMB: nil, profile: nil), password: "Abcdefgh1234")).contains("name of a role"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: "NOPE", quotaMB: nil, profile: nil), password: "Abcdefgh1234")).contains("no tablespace"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: "USERS", quotaMB: 0, profile: nil), password: "Abcdefgh1234")).contains("between 1 MB"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: nil, quotaMB: 10, profile: nil), password: "Abcdefgh1234")).contains("needs a tablespace"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: nil, quotaMB: nil, profile: "NOPE"), password: "Abcdefgh1234")).contains("no profile"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: nil, quotaMB: nil, profile: nil), password: nil)).contains("password is needed"))
        XCTAssertTrue(why(plan(.createUser(name: "x", tablespace: nil, quotaMB: nil, profile: nil), password: "ab\"cdefghijkl")).contains("double quote"))
    }
    func testPasswordChangeLockGrantAndRevokeStatements() throws {
        let pw = try plan(.setPassword(user: "APP"), password: "Abcdefgh1234").get()
        XCTAssertEqual(pw.statements[0].sql, #"ALTER USER "APP" IDENTIFIED BY "Abcdefgh1234""#); XCTAssertEqual(pw.statements[0].display, #"ALTER USER "APP" IDENTIFIED BY ********"#)
        XCTAssertEqual(try plan(.setLocked(user: "APP", locked: true)).get().statements[0].sql, #"ALTER USER "APP" ACCOUNT LOCK"#)
        XCTAssertEqual(try plan(.setLocked(user: "OLD", locked: false)).get().statements[0].sql, #"ALTER USER "OLD" ACCOUNT UNLOCK"#)
        XCTAssertTrue(why(plan(.setLocked(user: "OLD", locked: true))).contains("already locked")); XCTAssertTrue(why(plan(.setLocked(user: "APP", locked: false))).contains("not locked"))
        XCTAssertEqual(try plan(.grantSystem([.createSession, .createTable], to: "APP")).get().statements[0].sql, #"GRANT CREATE SESSION, CREATE TABLE TO "APP""#)
        XCTAssertEqual(try plan(.revokeSystem([.createTable], from: "APP")).get().statements[0].sql, #"REVOKE CREATE TABLE FROM "APP""#)
        XCTAssertTrue(try plan(.revokeSystem([.createSession], from: "APP")).get().warnings.contains { $0.contains("can no longer log in") })
        XCTAssertEqual(try plan(.grantRole("CONNECT", to: "APP")).get().statements[0].sql, #"GRANT "CONNECT" TO "APP""#)
        XCTAssertEqual(try plan(.revokeRole("APP_READ", from: "APP")).get().statements[0].sql, #"REVOKE "APP_READ" FROM "APP""#)
        let objs = [OraObject(owner: "SCOTT", name: "EMP", type: "TABLE"), OraObject(owner: "SCOTT", name: "DEPT", type: "VIEW")]
        let g = try plan(.grantObject([.select, .update], objects: objs, to: "APP")).get()
        XCTAssertEqual(g.statements.map(\.sql), [#"GRANT SELECT, UPDATE ON "SCOTT"."EMP" TO "APP""#, #"GRANT SELECT, UPDATE ON "SCOTT"."DEPT" TO "APP""#])
        XCTAssertEqual(try plan(.revokeObject([.select], objects: objs, from: "APP")).get().statements[0].sql, #"REVOKE SELECT ON "SCOTT"."EMP" FROM "APP""#)
    }
    func testAnAwkwardNameStaysInsideItsQuotes() throws {
        let objs = [OraObject(owner: "SCOTT", name: #"WE"IRD'; DROP TABLE X--"#, type: "TABLE")]
        let s = try plan(.grantObject([.select], objects: objs, to: "APP")).get().statements[0].sql
        XCTAssertEqual(s, #"GRANT SELECT ON "SCOTT"."WE""IRD'; DROP TABLE X--" TO "APP""#)
        let checkSQL = try plan(.grantObject([.select], objects: objs, to: "APP")).get().checks[0].sql
        XCTAssertTrue(checkSQL.contains("'SCOTT.WE\"IRD''; DROP TABLE X--'"), checkSQL)
    }

    // MARK: real Oracle

    private let env = ProcessInfo.processInfo.environment
    private func dba() throws -> DirectDatabase {
        guard env["HOLD_ORAADMIN"] != nil, let host = env["DIRECT_ORA_HOST"], let port = env["DIRECT_ORA_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_ORAADMIN / DIRECT_ORA_* not set") }
        var d = DirectDatabase()
        d.kind = .oracle; d.host = host; d.port = port; d.database = env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1"; d.username = env["DIRECT_ORA_USER"] ?? "SYSTEM"; d.name = "ora-admin"; d.allowAdmin = true
        return d
    }
    private var pw: String { env["DIRECT_ORA_PASSWORD"] ?? "" }
    private func exec(_ sql: String) async throws { try await OracleDirect.withConnection(try dba(), password: pw) { c in _ = try await OracleDirect.rows(c, sql) } }
    private func cleanUp() async {
        guard env["HOLD_ORAADMIN"] != nil else { return }
        for u in ["F83_NEW", "F83_APP"] { try? await exec("DROP USER \(u) CASCADE") }
        try? await exec("DROP ROLE F83_READ"); try? await exec("DROP ROLE F83_POWER"); try? await exec("DROP USER F83_OWNER CASCADE")
    }
    override func tearDown() async throws { await cleanUp() }

    private func apply(_ r: Result<RolePlan, OracleUserAdmin.Refusal>) async throws -> RoleOutcome {
        let p = try r.get()
        return try await OracleDirect.applyUserChange(try dba(), password: pw, statements: p.statements, checks: p.checks)
    }
    private func catalogNow() async throws -> OraUserCatalog { try await OracleDirect.userCatalog(try dba(), password: pw) }

    func testARealOracleCatalogMarksItsOwnAccountsAndTheOnesWithPower() async throws {
        _ = try dba(); await cleanUp()
        try await exec("CREATE USER F83_APP IDENTIFIED BY \"Abcdefgh1234\""); try await exec("GRANT CREATE SESSION TO F83_APP")
        try await exec("CREATE ROLE F83_POWER"); try await exec("GRANT CREATE USER TO F83_POWER"); try await exec("CREATE ROLE F83_READ")
        try await exec("CREATE USER F83_OWNER IDENTIFIED BY \"Abcdefgh1234\""); try await exec("GRANT CREATE SESSION TO F83_OWNER"); try await exec("GRANT F83_POWER TO F83_OWNER")
        let c = try await catalogNow()
        XCTAssertEqual(c.me, (env["DIRECT_ORA_USER"] ?? "SYSTEM").uppercased())
        func u(_ n: String) -> OraUser? { c.users.first { $0.name == n } }
        XCTAssertEqual(u("SYS")?.maintained, true); XCTAssertEqual(u("SYS")?.privileged, true)
        XCTAssertEqual(u("F83_APP")?.maintained, false); XCTAssertEqual(u("F83_APP")?.privileged, false)
        XCTAssertEqual(u("F83_APP")?.status, "OPEN")
        XCTAssertEqual(u("F83_OWNER")?.privileged, true, "CREATE USER reached through a role")
        XCTAssertEqual(c.roles.first { $0.name == "F83_READ" }?.privileged, false); XCTAssertEqual(c.roles.first { $0.name == "F83_POWER" }?.privileged, true)
        XCTAssertEqual(c.roles.first { $0.name == "DBA" }?.privileged, true); XCTAssertEqual(c.roles.first { $0.name == "CONNECT" }?.privileged, false)
        XCTAssertTrue(c.tablespaces.contains("USERS")); XCTAssertTrue(c.profiles.contains("DEFAULT"))
        let refused = OracleUserAdmin.plan(.grantRole("F83_POWER", to: "F83_APP"), catalog: c)
        XCTAssertTrue(why(refused).contains("power privilege"), why(refused))
    }

    func testCreateChangeAndRevokeOnARealOracleEachReadBackAndTheLoginReallyWorks() async throws {
        _ = try dba(); await cleanUp()
        // a schema with two tables to share
        try await exec("CREATE USER F83_OWNER IDENTIFIED BY \"Abcdefgh1234\" QUOTA 10M ON USERS"); try await exec("GRANT CREATE SESSION, CREATE TABLE TO F83_OWNER")
        for t in ["T1", "T2"] { try await exec("CREATE TABLE F83_OWNER.\(t) (id NUMBER)"); try await exec("INSERT INTO F83_OWNER.\(t) VALUES (1)") }
        try await exec("COMMIT"); try await exec("CREATE ROLE F83_READ")

        var c = try await catalogNow()
        // create: the user exists, is open, can log in
        let created = try await apply(OracleUserAdmin.plan(.createUser(name: "f83_new", tablespace: "USERS", quotaMB: 5, profile: nil), catalog: c, password: "Zyxwvuts9876"))
        XCTAssertTrue(created.checks.allSatisfy(\.met), created.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        var login = try dba(); login.username = "F83_NEW"
        let who = try await OracleDirect.withConnection(login, password: "Zyxwvuts9876") { conn in
            try await OracleDirect.rows(conn, "SELECT SYS_CONTEXT('USERENV', 'SESSION_USER') AS V FROM dual").first.flatMap { try? $0["V"].decode(String.self) }
        }
        XCTAssertEqual(who, "F83_NEW", "the new user can log in with the password that was set")

        c = try await catalogNow()
        let access = try await OracleDirect.userAccess(try dba(), password: pw, user: "F83_NEW")
        XCTAssertEqual(access.systemPrivileges.map(\.privilege), ["CREATE SESSION"]); XCTAssertEqual(access.quotas.first?.tablespace, "USERS"); XCTAssertEqual(access.quotas.first?.maxBytes, 5 * 1_048_576)

        // system privileges and a role
        let sys = try await apply(OracleUserAdmin.plan(.grantSystem([.createTable, .createView], to: "F83_NEW"), catalog: c)); XCTAssertTrue(sys.checks.allSatisfy(\.met))
        let rg = try await apply(OracleUserAdmin.plan(.grantRole("F83_READ", to: "F83_NEW"), catalog: c)); XCTAssertTrue(rg.checks.allSatisfy(\.met))
        let a2 = try await OracleDirect.userAccess(try dba(), password: pw, user: "F83_NEW")
        XCTAssertEqual(Set(a2.systemPrivileges.map(\.privilege)), ["CREATE SESSION", "CREATE TABLE", "CREATE VIEW"]); XCTAssertEqual(a2.roles.map(\.role), ["F83_READ"])

        // object privileges on both tables; the user really can read them, then really cannot
        let objs = try await OracleDirect.schemaObjects(try dba(), password: pw, owner: "F83_OWNER")
        XCTAssertEqual(objs.map(\.name), ["T1", "T2"])
        let og = try await apply(OracleUserAdmin.plan(.grantObject([.select], objects: objs, to: "F83_NEW"), catalog: c))
        XCTAssertTrue(og.checks.allSatisfy(\.met), og.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n")); XCTAssertEqual(og.checks.first?.total, 2)
        let count = try await OracleDirect.withConnection(login, password: "Zyxwvuts9876") { conn in
            try await OracleDirect.rows(conn, "SELECT COUNT(*) AS N FROM F83_OWNER.T1").first.flatMap { try? $0["N"].decode(Int.self) }
        }
        XCTAssertEqual(count, 1)
        let orv = try await apply(OracleUserAdmin.plan(.revokeObject([.select], objects: objs, from: "F83_NEW"), catalog: c))
        XCTAssertTrue(orv.checks.allSatisfy(\.met), orv.checks.map { RoleAdmin.describe($0) }.joined(separator: "\n"))
        do {
            _ = try await OracleDirect.withConnection(login, password: "Zyxwvuts9876") { conn in try await OracleDirect.rows(conn, "SELECT COUNT(*) AS N FROM F83_OWNER.T1") }
            XCTFail("after the revoke the user must be refused")
        } catch { XCTAssertTrue((error as? OracleSQLError)?.serverInfo?.number == 942, "ORA-00942 expected, got \(error)") }

        // revoke what was given
        let rr = try await apply(OracleUserAdmin.plan(.revokeRole("F83_READ", from: "F83_NEW"), catalog: c)); XCTAssertTrue(rr.checks.allSatisfy(\.met))
        let rs = try await apply(OracleUserAdmin.plan(.revokeSystem([.createView], from: "F83_NEW"), catalog: c)); XCTAssertTrue(rs.checks.allSatisfy(\.met))

        // lock: the login is refused (ORA-28000); unlock: it works again
        c = try await catalogNow()
        let lk = try await apply(OracleUserAdmin.plan(.setLocked(user: "F83_NEW", locked: true), catalog: c)); XCTAssertTrue(lk.checks.allSatisfy(\.met))
        do { _ = try await OracleDirect.withConnection(login, password: "Zyxwvuts9876") { _ in 1 }; XCTFail("a locked account must be refused") }
        catch { XCTAssertTrue("\(error)".contains("28000") || ((error as? OracleSQLError)?.serverInfo?.number == 28000), "ORA-28000 expected, got \(error)") }
        c = try await catalogNow()
        XCTAssertEqual(c.users.first { $0.name == "F83_NEW" }?.locked, true)
        let ul = try await apply(OracleUserAdmin.plan(.setLocked(user: "F83_NEW", locked: false), catalog: c)); XCTAssertTrue(ul.checks.allSatisfy(\.met))

        // a new password: the old one stops working and the new one works
        c = try await catalogNow()
        let np = try await apply(OracleUserAdmin.plan(.setPassword(user: "F83_NEW"), catalog: c, password: "Newpass123456")); XCTAssertTrue(np.checks.allSatisfy(\.met))
        do { _ = try await OracleDirect.withConnection(login, password: "Zyxwvuts9876") { _ in 1 }; XCTFail("the old password must be refused") } catch {}
        let ok = try await OracleDirect.withConnection(login, password: "Newpass123456") { _ in true }
        XCTAssertTrue(ok)
    }

    func testAFailureStopsTheRunAndSaysWhatWasAlreadyApplied() async throws {
        _ = try dba(); await cleanUp()
        try await exec("CREATE USER F83_APP IDENTIFIED BY \"Abcdefgh1234\""); try await exec("GRANT CREATE SESSION TO F83_APP")
        let c = try await catalogNow()
        // a GRANT on a table that does not exist: the first statement is applied (Oracle commits it), the second fails, and the third never runs
        let p = try OracleUserAdmin.plan(.grantRole("CONNECT", to: "F83_APP"), catalog: c).get()
        let bad = RoleStatement(display: #"GRANT SELECT ON "SYSTEM"."F83_NO_SUCH_TABLE" TO "F83_APP""#, sql: #"GRANT SELECT ON "SYSTEM"."F83_NO_SUCH_TABLE" TO "F83_APP""#)
        do {
            _ = try await OracleDirect.applyUserChange(try dba(), password: pw, statements: p.statements + [bad, p.statements[0]], checks: [])
            XCTFail("the second statement must fail")
        } catch {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("Failed: GRANT SELECT ON \"SYSTEM\".\"F83_NO_SUCH_TABLE\""), text)
            XCTAssertTrue(text.contains("Already applied") && text.contains(#"GRANT "CONNECT" TO "F83_APP""#), text)
        }
        let access = try await OracleDirect.userAccess(try dba(), password: pw, user: "F83_APP")
        XCTAssertEqual(access.roles.map(\.role), ["CONNECT"], "the first statement stayed applied")
    }
}
