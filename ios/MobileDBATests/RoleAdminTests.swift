import XCTest
@testable import MobileDBA

/// F30: the rules for creating users and changing permissions. Pure: nothing here talks to a database (RoleAdminIntegrationTests does).
final class RoleAdminTests: XCTestCase {
    private func role(_ name: String, login: Bool = true, superuser: Bool = false, createRole: Bool = false, memberOf: [String] = []) -> PGRole {
        PGRole(name: name, canLogin: login, superuser: superuser, createRole: createRole, createDb: false, replication: false, bypassRLS: false, inherits: true,
               connectionLimit: -1, validUntil: nil, memberOf: memberOf, members: [])
    }
    private func catalog(_ extra: [PGRole] = []) -> PGRoleCatalog {
        PGRoleCatalog(me: "admin", database: "shop", roles: [role("admin", superuser: true), role("alice"), role("bob"), role("readers", login: false),
                                                              role("boss", superuser: true), role("hr_admin", createRole: true),
                                                              role("pg_monitor", login: false), role("pg_write_all_data", login: false),
                                                              role("pg_execute_server_program", login: false)] + extra,
                      schemas: ["public", "sales"])
    }
    private func plan(_ c: RoleChange, _ cat: PGRoleCatalog? = nil, password: String? = nil) -> RolePlan? {
        if case let .success(p) = RoleAdmin.plan(c, catalog: cat ?? catalog(), password: password) { return p }
        return nil
    }
    private func refusal(_ c: RoleChange, _ cat: PGRoleCatalog? = nil, password: String? = nil) -> String? {
        if case let .failure(.why(w)) = RoleAdmin.plan(c, catalog: cat ?? catalog(), password: password) { return w }
        return nil
    }

    // MARK: quoting

    func testQuotingKeepsEverythingInsideTheQuotes() {
        XCTAssertEqual(RoleAdmin.quoteIdent("alice"), "\"alice\"")
        XCTAssertEqual(RoleAdmin.quoteIdent("we\"ird"), "\"we\"\"ird\"", "a quote is doubled")
        XCTAssertEqual(RoleAdmin.quoteIdent("x\"; DROP TABLE t;--"), "\"x\"\"; DROP TABLE t;--\"")
        XCTAssertEqual(RoleAdmin.quoteLiteral("o'brien"), "'o''brien'")
        XCTAssertEqual(RoleAdmin.quoteLiteral("a\\b"), "E'a\\\\b'", "a backslash switches to an escape string so it cannot swallow the closing quote")
        XCTAssertEqual(RoleAdmin.quoteLiteral("a\\'; DROP"), "E'a\\\\''; DROP'")
    }

    // MARK: membership is inherited (a role that belongs to a powerful one hands out the same power)

    func testARoleThatBelongsToASuperuserOrAUserManagerOrADangerousRoleIsNotHandedOut() {
        let cat = catalog([role("ops", memberOf: ["boss"]), role("deploy", memberOf: ["ops"]), role("ftp", memberOf: ["pg_write_server_files"]), role("mgr", memberOf: ["hr_admin"]), role("clean", memberOf: ["readers"])])
        for r in ["ops", "deploy", "ftp", "mgr"] {
            XCTAssertNotNil(refusal(.grantRole(r, to: "alice"), cat), "\(r) is powerful through its own membership")
            XCTAssertNotNil(refusal(.createUser(name: "newbie", login: false, connectionLimit: nil, validUntil: nil, memberOf: [r]), cat), "also when creating a user with it")
        }
        XCTAssertTrue(refusal(.grantRole("deploy", to: "alice"), cat)!.contains("\"boss\""), "it names the superuser at the end of the chain")
        XCTAssertNil(refusal(.grantRole("clean", to: "alice"), cat), "a role whose chain is harmless is fine")
        XCTAssertNil(refusal(.grantRole("readers", to: "alice"), cat))
    }
    func testALoopOfMembershipsDoesNotHangTheCheck() {
        let cat = catalog([role("a", memberOf: ["b"]), role("b", memberOf: ["a"])])
        XCTAssertNil(refusal(.grantRole("a", to: "alice"), cat))
    }

    // MARK: names and passwords

    func testNames() {
        for ok in ["alice", "Alice_2", "_svc", "a", String(repeating: "x", count: 63)] { XCTAssertNil(RoleAdmin.nameProblem(ok), ok) }
        for bad in ["", "1abc", "has space", "a-b", "a;b", "a\"b", "ünal", "emoji😀", String(repeating: "x", count: 64), "pg_special", "PG_X", "public", "None", "CURRENT_USER", "user"] {
            XCTAssertNotNil(RoleAdmin.nameProblem(bad), "\(bad) should be refused")
        }
    }

    func testPasswords() {
        XCTAssertNil(RoleAdmin.passwordProblem("correct horse 9"))
        XCTAssertNotNil(RoleAdmin.passwordProblem("short"), "too short")
        XCTAssertNotNil(RoleAdmin.passwordProblem(String(repeating: "a", count: 300)), "too long")
        XCTAssertNotNil(RoleAdmin.passwordProblem("pässword-with-accent"), "plain keyboard characters only")
        XCTAssertNotNil(RoleAdmin.passwordProblem("tab\there-and-more"), "no control characters")
    }

    func testGeneratedPasswordsAreStrongAndDifferent() {
        let a = RoleAdmin.generatePassword(), b = RoleAdmin.generatePassword()
        XCTAssertEqual(a.count, 24); XCTAssertNotEqual(a, b)
        XCTAssertNil(RoleAdmin.passwordProblem(a))
        XCTAssertTrue(a.allSatisfy { $0.isLetter || $0.isNumber }, "nothing awkward to type")
        XCTAssertFalse(a.contains("l") || a.contains("O") || a.contains("0") || a.contains("1") || a.contains("I"), "no look-alikes")
        XCTAssertEqual(Set((0 ..< 50).map { _ in RoleAdmin.generatePassword() }).count, 50)
    }

    // MARK: SCRAM

    func testTheVerifierMatchesAnIndependentImplementation() {
        let v = RoleAdmin.scramVerifier(password: "pencil", salt: Data(0 ..< 16))
        XCTAssertEqual(v, "SCRAM-SHA-256$4096:AAECAwQFBgcICQoLDA0ODw==$zHCdol2044/ZyWzPLi7oxApCkamKw9Z+E4U/QApd/5Y=:dd5peBOitVnLNFu7VmwP+HiDaaw4OUCv396eVCWhYiE=",
                       "computed with Python's hashlib and hmac for the same password and salt")
    }

    func testEachVerifierHasItsOwnSaltAndNeverContainsThePassword() {
        let a = RoleAdmin.scramVerifier(password: "pencil-pencil")!, b = RoleAdmin.scramVerifier(password: "pencil-pencil")!
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(a.contains("pencil"))
        XCTAssertTrue(a.hasPrefix("SCRAM-SHA-256$4096:"))
    }

    // MARK: create a user

    func testCreateUserSpellsOutEverythingAndHidesThePassword() throws {
        let p = try XCTUnwrap(plan(.createUser(name: "carol", login: true, connectionLimit: 5, validUntil: nil, memberOf: ["readers"]), password: "a long password 1"))
        XCTAssertEqual(p.confirmWord, "carol")
        XCTAssertEqual(p.statements.count, 2)
        let create = p.statements[0]
        XCTAssertEqual(create.display, "CREATE ROLE \"carol\" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '********' CONNECTION LIMIT 5")
        XCTAssertFalse(create.display.contains("SCRAM"), "the preview never shows even the verifier")
        XCTAssertTrue(create.sql.contains("PASSWORD 'SCRAM-SHA-256$4096:"), create.sql)
        XCTAssertFalse(create.sql.contains("a long password 1"), "the clear text is never in what is sent")
        XCTAssertEqual(p.statements[1].sql, "GRANT \"readers\" TO \"carol\"")
        XCTAssertEqual(p.checks.count, 2)
        XCTAssertTrue(p.warnings.contains { $0.contains("shown once") })
    }

    func testAGroupRoleNeedsNoPasswordAndCannotLogIn() throws {
        let p = try XCTUnwrap(plan(.createUser(name: "auditors", login: false, connectionLimit: nil, validUntil: nil, memberOf: [])))
        XCTAssertEqual(p.statements.map(\.sql), ["CREATE ROLE \"auditors\" NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS"])
    }

    func testExpiryIsWrittenAsAnExactTime() throws {
        let until = Date(timeIntervalSince1970: 4_102_444_800)       // 2100-01-01T00:00:00Z
        let p = try XCTUnwrap(plan(.createUser(name: "temp1", login: true, connectionLimit: nil, validUntil: until, memberOf: []), password: "a long password 1"))
        XCTAssertTrue(p.statements[0].sql.hasSuffix("VALID UNTIL '2100-01-01T00:00:00Z'"), p.statements[0].sql)
    }

    func testCreateUserRefusals() {
        let pw = "a long password 1"
        XCTAssertNotNil(refusal(.createUser(name: "alice", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: pw), "exists")
        XCTAssertNotNil(refusal(.createUser(name: "ALICE", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: pw), "exists in another case")
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: [])), "needs a password")
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: []), password: "short"))
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: 0, validUntil: nil, memberOf: []), password: pw))
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: 99_999, validUntil: nil, memberOf: []), password: pw))
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: Date(timeIntervalSince1970: 1000), memberOf: []), password: pw), "in the past")
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: ["boss"]), password: pw), "a superuser role")
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: ["hr_admin"]), password: pw), "a role that manages users")
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: ["pg_execute_server_program"]), password: pw))
        XCTAssertNotNil(refusal(.createUser(name: "new1", login: true, connectionLimit: nil, validUntil: nil, memberOf: ["ghost"]), password: pw), "no such role")
    }

    // MARK: grant and revoke

    func testGrantAndRevokeSQL() throws {
        XCTAssertEqual(try XCTUnwrap(plan(.grant([.select], on: .tablesInSchema("sales"), to: "alice"))).statements.map(\.sql),
                       ["GRANT SELECT ON ALL TABLES IN SCHEMA \"sales\" TO \"alice\""])
        XCTAssertEqual(try XCTUnwrap(plan(.grant([.delete, .select, .update, .insert], on: .tablesInSchema("public"), to: "alice"))).statements.map(\.sql),
                       ["GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA \"public\" TO \"alice\""], "always in the same order")
        XCTAssertEqual(try XCTUnwrap(plan(.grant([.usage], on: .schema("sales"), to: "bob"))).statements.map(\.sql), ["GRANT USAGE ON SCHEMA \"sales\" TO \"bob\""])
        XCTAssertEqual(try XCTUnwrap(plan(.grant([.connect], on: .database, to: "bob"))).statements.map(\.sql), ["GRANT CONNECT ON DATABASE \"shop\" TO \"bob\""])
        XCTAssertEqual(try XCTUnwrap(plan(.revoke([.select, .insert], on: .tablesInSchema("sales"), from: "alice"))).statements.map(\.sql),
                       ["REVOKE SELECT, INSERT ON ALL TABLES IN SCHEMA \"sales\" FROM \"alice\""])
        XCTAssertEqual(try XCTUnwrap(plan(.revoke([.connect], on: .database, from: "bob"))).statements.map(\.sql), ["REVOKE CONNECT ON DATABASE \"shop\" FROM \"bob\""])
    }

    func testEveryGrantAndRevokeComesWithItsReadBack() throws {
        let g = try XCTUnwrap(plan(.grant([.select, .insert], on: .tablesInSchema("sales"), to: "alice")))
        XCTAssertEqual(g.checks.count, 2); XCTAssertTrue(g.checks.allSatisfy { $0.expectAllowed })
        XCTAssertTrue(g.checks[0].sql.contains("has_table_privilege('alice'"), g.checks[0].sql)
        let r = try XCTUnwrap(plan(.revoke([.usage], on: .schema("sales"), from: "alice")))
        XCTAssertFalse(r.checks[0].expectAllowed)
        XCTAssertTrue(r.warnings.contains { $0.contains("PUBLIC") }, "a revoke says what it cannot take away")
    }

    func testGrantRefusals() {
        XCTAssertNotNil(refusal(.grant([], on: .database, to: "alice")), "nothing picked")
        XCTAssertNotNil(refusal(.grant([.select], on: .database, to: "alice")), "SELECT does not apply to a database")
        XCTAssertNotNil(refusal(.grant([.connect], on: .schema("sales"), to: "alice")))
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("nope"), to: "alice")), "no such schema")
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("sales"), to: "ghost")), "no such user")
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("sales"), to: "boss")), "a superuser")
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("sales"), to: "hr_admin")), "a role that manages users")
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("sales"), to: "pg_monitor")), "PostgreSQL's own role")
        XCTAssertNotNil(refusal(.grant([.select], on: .tablesInSchema("sales"), to: "admin")), "the user the phone connects as")
        XCTAssertNotNil(refusal(.revoke([.select], on: .tablesInSchema("sales"), from: "admin")), "revoking from itself could lock the phone out")
    }

    func testWarningsForWhatIsPowerful() throws {
        let w = try XCTUnwrap(plan(.grant([.select, .update], on: .tablesInSchema("sales"), to: "alice"))).warnings
        XCTAssertTrue(w.contains { $0.contains("change data in every existing table") })
        let c = try XCTUnwrap(plan(.grant([.create], on: .schema("sales"), to: "alice"))).warnings
        XCTAssertTrue(c.contains { $0.contains("create objects") })
        let ro = try XCTUnwrap(plan(.grant([.select], on: .tablesInSchema("sales"), to: "alice"))).warnings
        XCTAssertTrue(ro.contains { $0.contains("not tables made later") || $0.contains("tables made later") })
    }

    // MARK: membership, password, login

    func testMembership() throws {
        XCTAssertEqual(try XCTUnwrap(plan(.grantRole("readers", to: "alice"))).statements.map(\.sql), ["GRANT \"readers\" TO \"alice\""])
        XCTAssertEqual(try XCTUnwrap(plan(.grantRole("pg_monitor", to: "alice"))).statements.map(\.sql), ["GRANT \"pg_monitor\" TO \"alice\""])
        XCTAssertEqual(try XCTUnwrap(plan(.revokeRole("readers", from: "alice"))).statements.map(\.sql), ["REVOKE \"readers\" FROM \"alice\""])
        XCTAssertNotNil(refusal(.grantRole("boss", to: "alice")), "a superuser role")
        XCTAssertNotNil(refusal(.grantRole("hr_admin", to: "alice")), "a role that manages users")
        XCTAssertNotNil(refusal(.grantRole("pg_execute_server_program", to: "alice")))
        XCTAssertNotNil(refusal(.grantRole("alice", to: "alice")), "itself")
        let loop = catalog().roles.map { $0.name == "readers" ? role("readers", login: false, memberOf: ["bob"]) : $0 }
        let cat = PGRoleCatalog(me: "admin", database: "shop", roles: loop, schemas: ["public"])
        XCTAssertNotNil(refusal(.grantRole("readers", to: "bob"), cat), "readers already belongs to bob: that would be a loop")
        let w = try XCTUnwrap(plan(.grantRole("pg_write_all_data", to: "alice"))).warnings
        XCTAssertTrue(w.contains { $0.contains("every table") })
    }

    func testPasswordChange() throws {
        let p = try XCTUnwrap(plan(.setPassword(role: "alice"), password: "another long one 7"))
        XCTAssertEqual(p.statements[0].display, "ALTER ROLE \"alice\" PASSWORD '********'")
        XCTAssertTrue(p.statements[0].sql.hasPrefix("ALTER ROLE \"alice\" PASSWORD 'SCRAM-SHA-256$"))
        XCTAssertNotNil(refusal(.setPassword(role: "alice"), password: "short"))
        XCTAssertNotNil(refusal(.setPassword(role: "alice")), "no password given")
        XCTAssertNotNil(refusal(.setPassword(role: "boss"), password: "another long one 7"), "a superuser")
        XCTAssertNotNil(refusal(.setPassword(role: "admin"), password: "another long one 7"), "itself")
    }

    func testLoginSwitch() throws {
        XCTAssertEqual(try XCTUnwrap(plan(.setLogin(role: "alice", allowed: false))).statements.map(\.sql), ["ALTER ROLE \"alice\" NOLOGIN"])
        XCTAssertEqual(try XCTUnwrap(plan(.setLogin(role: "alice", allowed: true))).statements.map(\.sql), ["ALTER ROLE \"alice\" LOGIN"])
        XCTAssertNotNil(refusal(.setLogin(role: "boss", allowed: false)))
        XCTAssertNotNil(refusal(.setLogin(role: "admin", allowed: false)), "it would lock the phone out")
    }

    // MARK: hostile names that already exist on the server

    func testAnAwkwardExistingNameCannotBreakOutOfItsQuotes() throws {
        let nasty = "we\"ird'; DROP TABLE victim;--"
        let cat = catalog([role(nasty)])
        let p = try XCTUnwrap(plan(.grant([.select], on: .tablesInSchema("public"), to: nasty), cat))
        XCTAssertEqual(p.statements[0].sql, "GRANT SELECT ON ALL TABLES IN SCHEMA \"public\" TO \"we\"\"ird'; DROP TABLE victim;--\"")
        XCTAssertTrue(p.checks[0].sql.contains("has_table_privilege('we\"ird''; DROP TABLE victim;--'"), p.checks[0].sql)
    }

    func testTheOutcomeSentences() {
        let ok = RoleCheckResult(label: "bob can SELECT on all tables in schema sales", allowed: 3, total: 3, expectAllowed: true)
        XCTAssertTrue(ok.met)
        let part = RoleCheckResult(label: "bob can SELECT on all tables in schema sales", allowed: 1, total: 3, expectAllowed: true)
        XCTAssertFalse(part.met)
        XCTAssertTrue(RoleAdmin.describe(part).contains("1 of 3"))
        let still = RoleCheckResult(label: "bob can CONNECT on database shop", allowed: 1, total: 1, expectAllowed: false)
        XCTAssertFalse(still.met)
        XCTAssertTrue(RoleAdmin.describe(still).contains("Still true (through PUBLIC or another role)"))
        let empty = RoleCheckResult(label: "x", allowed: 0, total: 0, expectAllowed: true)
        XCTAssertFalse(empty.met, "granting on a schema with no tables proves nothing")
    }

    // MARK: switches

    func testTheSwitchIsOffByDefaultAndAFileCannotTurnItOn() throws {
        XCTAssertFalse(DirectDatabase().allowAdmin)
        let old = #"{"id":"\#(UUID().uuidString)","name":"Old","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}"#
        XCTAssertFalse(try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8)).allowAdmin)
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"; db.allowAdmin = true
        let payload = TransferPayload(includesSecrets: false, entries: [TransferPayload.Entry(database: db)])
        let plan = try Transfer.plan(payload, existing: [])
        XCTAssertEqual(plan.toAdd.count, 1)
        XCTAssertFalse(plan.toAdd[0].database.allowAdmin, "an imported database never arrives with write access to users switched on")
        var oracle = db; oracle.kind = .oracle
        XCTAssertTrue(oracle.asTarget.allowAdmin, "Oracle has been offered since F83 (users and permissions for Oracle)")
        let oraPlan = try Transfer.plan(TransferPayload(includesSecrets: false, entries: [TransferPayload.Entry(database: oracle)]), existing: [])
        XCTAssertFalse(oraPlan.toAdd[0].database.allowAdmin, "an imported Oracle database also arrives with the switch off")
    }
}
