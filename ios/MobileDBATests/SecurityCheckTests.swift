import XCTest
import PostgresNIO
@testable import MobileDBA

/// F53: the rules (pure) and a real catalog (TEST_RUNNER_HOLD_SECURITY=1, SECURITY_PORT; superuser `postgres`, trust authentication).
final class SecurityCheckTests: XCTestCase {
    private func role(_ n: String, login: Bool = true, superuser: Bool = false, createRole: Bool = false, repl: Bool = false, rls: Bool = false, until: Date? = nil) -> PGSecurityRole {
        PGSecurityRole(name: n, superuser: superuser, login: login, createRole: createRole, createDb: false, replication: repl, bypassRLS: rls, validUntil: until)
    }
    private func facts(_ roles: [PGSecurityRole] = [], _ edit: (inout SecurityFacts) -> Void = { _ in }) -> SecurityFacts {
        var f = SecurityFacts(); f.me = "admin"; f.roles = roles + [role("admin", superuser: true)]
        f.noPassword = []; f.md5Passwords = []; f.passwordEncryption = "scram-sha-256"; f.ssl = "on"; f.publicCanCreateInPublicSchema = false
        f.definerWithoutSearchPath = []; f.untrustedLanguages = []; f.dangerousMembers = []
        edit(&f); return f
    }
    private func item(_ f: SecurityFacts, _ id: String) -> SecurityItem { SecurityRules.items(f).first { $0.id == id }! }

    func testAHardenedServerHasNothingToLookAt() {
        XCTAssertTrue(SecurityRules.findings(SecurityRules.items(facts())).isEmpty)
        XCTAssertTrue(SecurityRules.items(facts()).allSatisfy { $0.level <= .info })
    }
    func testSuperusersAreCountedNotJustNamed() {
        XCTAssertEqual(item(facts(), "superusers").level, .ok)
        XCTAssertEqual(item(facts([role("a", superuser: true)]), "superusers").level, .info)
        XCTAssertEqual(item(facts([role("a", superuser: true), role("b", superuser: true)]), "superusers").level, .warning, "three login superusers")
        XCTAssertEqual(item(facts([role("grp", login: false, superuser: true), role("a", superuser: true)]), "superusers").names, ["a", "admin"], "a role that cannot log in is not a login superuser")
    }
    func testPasswordsMd5AndMissing() {
        XCTAssertEqual(item(facts { $0.md5Passwords = ["old"] }, "md5").level, .warning)
        XCTAssertEqual(item(facts { $0.md5Passwords = nil }, "md5").level, .notChecked)
        XCTAssertEqual(item(facts([role("mgr", createRole: true)]) { $0.noPassword = ["mgr"] }, "nopassword").level, .warning)
        XCTAssertEqual(item(facts([role("app")]) { $0.noPassword = ["app"] }, "nopassword").level, .info, "an ordinary user without a password is only worth a note")
        XCTAssertEqual(item(facts { $0.noPassword = nil }, "nopassword").level, .notChecked)
        XCTAssertEqual(item(facts { $0.passwordEncryption = "md5" }, "pwenc").level, .warning)
    }
    func testSslPublicSchemaDefinerLanguagesAndDangerousRoles() {
        XCTAssertEqual(item(facts { $0.ssl = "off" }, "ssl").level, .warning)
        XCTAssertEqual(item(facts { $0.publicCanCreateInPublicSchema = true }, "publiccreate").level, .warning)
        let d = item(facts { $0.definerWithoutSearchPath = ["public.f"] }, "definer"); XCTAssertEqual(d.level, .warning); XCTAssertEqual(d.names, ["public.f"])
        XCTAssertEqual(item(facts { $0.untrustedLanguages = ["plpython3u"] }, "languages").level, .warning)
        XCTAssertEqual(item(facts { $0.dangerousMembers = ["bob (pg_write_server_files)"] }, "dangerous").level, .warning)
    }
    func testExpiredAndPrivilegedLoginRolesAreNotes() {
        let past = Date().addingTimeInterval(-86_400), future = Date().addingTimeInterval(86_400)
        XCTAssertEqual(item(facts([role("old", until: past), role("new", until: future)]), "expired").names, ["old"])
        let p = item(facts([role("r", repl: true), role("c", createRole: true)]), "privileged"); XCTAssertEqual(p.level, .info); XCTAssertEqual(p.names.count, 2)
    }
    func testFindingsAreOnlyWarningsAndWorseAndNameWhatIsAffected() {
        let f = SecurityRules.findings(SecurityRules.items(facts { $0.ssl = "off"; $0.md5Passwords = ["a", "b"] }))
        XCTAssertEqual(f.count, 2); XCTAssertTrue(f.contains { $0.text.contains("a, b") })
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database(user: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_SECURITY"] != nil, let port = env["SECURITY_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_SECURITY / SECURITY_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "security"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private func cleanUp() async {
        guard env["HOLD_SECURITY"] != nil else { return }
        try? await exec("DROP SCHEMA IF EXISTS sc CASCADE")
        for r in ["sc_nopw", "sc_md5", "sc_exp", "sc_su1", "sc_su2", "sc_fw", "sc_plain"] { try? await exec("DROP OWNED BY \(r)"); try? await exec("DROP ROLE IF EXISTS \(r)") }
    }
    override func tearDown() async throws { await cleanUp() }

    func testARealCatalogShowsTheWeakSpotsAndAPlainUserSeesWhatItMay() async throws {
        _ = try database(); await cleanUp()
        try await exec("CREATE ROLE sc_nopw LOGIN CREATEROLE"); try await exec("CREATE ROLE sc_md5 LOGIN PASSWORD 'md5d41d8cd98f00b204e9800998ecf8427e'")
        try await exec("CREATE ROLE sc_exp LOGIN PASSWORD 'x' VALID UNTIL '2020-01-01'"); try await exec("CREATE ROLE sc_su1 LOGIN SUPERUSER"); try await exec("CREATE ROLE sc_su2 LOGIN SUPERUSER")
        try await exec("CREATE ROLE sc_fw LOGIN"); try await exec("GRANT pg_write_server_files TO sc_fw"); try await exec("CREATE ROLE sc_plain LOGIN")
        try await exec("CREATE SCHEMA sc")
        try await exec("CREATE FUNCTION sc.bad() RETURNS int LANGUAGE sql SECURITY DEFINER AS 'SELECT 1'")
        try await exec("CREATE FUNCTION sc.good() RETURNS int LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS 'SELECT 1'")
        try await exec("CREATE FUNCTION sc.plain() RETURNS int LANGUAGE sql AS 'SELECT 1'")

        let f = try await DirectBackend(db: try database(), password: "x").securityFacts()
        XCTAssertEqual(f.me, "postgres")
        let items = SecurityRules.items(f)
        func it(_ id: String) -> SecurityItem { items.first { $0.id == id }! }
        XCTAssertTrue(it("superusers").names.contains("sc_su1") && it("superusers").names.contains("sc_su2")); XCTAssertEqual(it("superusers").level, .warning)
        XCTAssertTrue(it("nopassword").names.contains("sc_nopw"), "a user manager without a password: \(it("nopassword").names)"); XCTAssertEqual(it("nopassword").level, .warning)
        XCTAssertEqual(it("md5").names.filter { $0.hasPrefix("sc_") }, ["sc_md5"]); XCTAssertEqual(it("md5").level, .warning)
        XCTAssertTrue(it("expired").names.contains("sc_exp"))
        XCTAssertEqual(it("definer").names.filter { $0.hasPrefix("sc.") }, ["sc.bad"], "the one with a fixed search_path and the plain one are fine")
        XCTAssertTrue(it("dangerous").names.contains("sc_fw (pg_write_server_files)"))
        XCTAssertTrue(it("privileged").names.contains { $0.hasPrefix("sc_nopw") })
        XCTAssertEqual(f.passwordEncryption, "scram-sha-256"); XCTAssertNotNil(f.ssl); XCTAssertNotNil(f.publicCanCreateInPublicSchema)

        // a plain user cannot read the stored passwords: those checks say so instead of "fine"
        let plain = try await DirectBackend(db: try database(user: "sc_plain"), password: "x").securityFacts()
        XCTAssertNil(plain.md5Passwords); XCTAssertNil(plain.noPassword)
        let pi = SecurityRules.items(plain)
        XCTAssertEqual(pi.first { $0.id == "md5" }?.level, .notChecked); XCTAssertEqual(pi.first { $0.id == "nopassword" }?.level, .notChecked)
        XCTAssertNotNil(plain.roles, "the roles themselves are readable by everyone")
    }
}
