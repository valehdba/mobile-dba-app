import XCTest
@testable import MobileDBA

/// F46: default privileges for new tables, and dropping a user that owns nothing. Pure rules.
final class RoleLifecycleTests: XCTestCase {
    private func role(_ name: String, login: Bool = true, superuser: Bool = false, createRole: Bool = false, members: [String] = []) -> PGRole {
        PGRole(name: name, canLogin: login, superuser: superuser, createRole: createRole, createDb: false, replication: false, bypassRLS: false, inherits: true,
               connectionLimit: -1, validUntil: nil, memberOf: [], members: members)
    }
    private let catalog = PGRoleCatalog(me: "admin", database: "shop",
        roles: [PGRole(name: "admin", canLogin: true, superuser: true, createRole: false, createDb: false, replication: false, bypassRLS: false, inherits: true, connectionLimit: -1, validUntil: nil, memberOf: [], members: []),
                PGRole(name: "alice", canLogin: true, superuser: false, createRole: false, createDb: false, replication: false, bypassRLS: false, inherits: true, connectionLimit: -1, validUntil: nil, memberOf: [], members: ["bob"]),
                PGRole(name: "bob", canLogin: true, superuser: false, createRole: false, createDb: false, replication: false, bypassRLS: false, inherits: true, connectionLimit: -1, validUntil: nil, memberOf: ["alice"], members: []),
                PGRole(name: "boss", canLogin: true, superuser: true, createRole: false, createDb: false, replication: false, bypassRLS: false, inherits: true, connectionLimit: -1, validUntil: nil, memberOf: [], members: []),
                PGRole(name: "pg_monitor", canLogin: false, superuser: false, createRole: false, createDb: false, replication: false, bypassRLS: false, inherits: true, connectionLimit: -1, validUntil: nil, memberOf: [], members: [])],
        schemas: ["public", "sales"])

    private func deps(_ r: String = "alice", owned: Int = 0, samples: [String] = [], privileges: Int = 0, sessions: Int = 0) -> PGRoleDependencies {
        PGRoleDependencies(role: r, owned: owned, ownedSamples: samples, privileges: privileges, sessions: sessions)
    }
    private func drop(_ d: PGRoleDependencies?, role r: String = "alice") -> Result<RolePlan, RoleAdmin.Refusal> { RoleAdmin.plan(.dropUser(role: r), catalog: catalog, dependencies: d) }

    // MARK: defaults

    func testDefaultGrantIsExactAndSaysWhatItDoesNotCover() throws {
        guard case let .success(p) = RoleAdmin.plan(.defaultGrant([.insert, .select], inSchema: "sales", owner: "admin", to: "alice"), catalog: catalog) else { return XCTFail() }
        XCTAssertEqual(p.statements.map(\.sql), ["ALTER DEFAULT PRIVILEGES FOR ROLE \"admin\" IN SCHEMA \"sales\" GRANT SELECT, INSERT ON TABLES TO \"alice\""])
        XCTAssertEqual(p.confirmWord, "alice"); XCTAssertEqual(p.checks.count, 2)
        XCTAssertTrue(p.checks.allSatisfy { $0.expectAllowed && $0.sql.contains("pg_default_acl") })
        XCTAssertTrue(p.warnings.joined().contains("Tables that exist now are not changed"))
    }
    func testDefaultRevokeExpectsNothing() throws {
        guard case let .success(p) = RoleAdmin.plan(.defaultRevoke([.select], inSchema: "public", owner: "admin", from: "alice"), catalog: catalog) else { return XCTFail() }
        XCTAssertTrue(p.statements[0].sql.hasSuffix("REVOKE SELECT ON TABLES FROM \"alice\"")); XCTAssertFalse(p.checks[0].expectAllowed)
    }
    func testDefaultsRefuseWhatDoesNotMakeSense() {
        func why(_ c: RoleChange) -> String? { if case let .failure(.why(w)) = RoleAdmin.plan(c, catalog: catalog) { return w }; return nil }
        XCTAssertNotNil(why(.defaultGrant([], inSchema: "public", owner: "admin", to: "alice")))
        XCTAssertNotNil(why(.defaultGrant([.connect], inSchema: "public", owner: "admin", to: "alice")), "CONNECT is not a table privilege")
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "nope", owner: "admin", to: "alice")))
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "public", owner: "ghost", to: "alice")))
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "public", owner: "boss", to: "alice")), "another superuser as the owner")
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "public", owner: "admin", to: "boss")), "to a superuser")
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "public", owner: "admin", to: "admin")), "to the phone's own user")
        XCTAssertNotNil(why(.defaultGrant([.select], inSchema: "public", owner: "pg_monitor", to: "alice")))
    }
    func testNamesAreQuotedInDefaults() {
        let cat = PGRoleCatalog(me: "admin", database: "d", roles: catalog.roles + [role("we\"ird")], schemas: ["a\"b"])
        guard case let .success(p) = RoleAdmin.plan(.defaultGrant([.select], inSchema: "a\"b", owner: "admin", to: "we\"ird"), catalog: cat) else { return XCTFail() }
        XCTAssertTrue(p.statements[0].sql.contains("IN SCHEMA \"a\"\"b\"") && p.statements[0].sql.hasSuffix("TO \"we\"\"ird\""), p.statements[0].sql)
    }

    // MARK: drop

    func testACleanUserCanBeDroppedWithTwoStepsOfConfirmation() throws {
        guard case let .success(p) = drop(deps()) else { return XCTFail() }
        XCTAssertEqual(p.statements.map(\.sql), ["DROP ROLE \"alice\""])
        XCTAssertEqual(p.confirmWord, "drop alice", "the user's name alone is not enough")
        XCTAssertFalse(p.checks[0].expectAllowed)
        XCTAssertTrue(p.warnings.joined().contains("bob belong"), "members lose their membership")
        XCTAssertTrue(p.warnings.joined().contains("cannot be undone"))
    }
    func testWhenTheGrantsCouldNotBeCountedThePlanSaysSo() {
        guard case let .success(p) = drop(PGRoleDependencies(role: "alice", owned: 0, ownedSamples: [], privileges: 0, sessions: 0, privilegesChecked: false)) else { return XCTFail() }
        XCTAssertTrue(p.warnings.first?.contains("could not be checked") ?? false, p.warnings.joined(separator: "\n"))
        guard case let .success(q) = drop(deps()) else { return XCTFail() }
        XCTAssertFalse(q.warnings.contains { $0.contains("could not be checked") })
    }
    func testNothingIsDroppedWithoutAnAnswerAboutWhatItOwns() {
        XCTAssertNotNil(drop(nil).failureText)
        XCTAssertNotNil(drop(deps("bob")).failureText, "the answer is about another user")
    }
    func testAUserThatOwnsOrHoldsOrIsConnectedIsRefusedWithTheList() {
        XCTAssertTrue(drop(deps(owned: 3, samples: ["public.a", "public.b", "public.c"])).failureText!.contains("public.a, public.b, public.c"))
        XCTAssertTrue(drop(deps(owned: 5, samples: ["public.a"])).failureText!.contains("…"))
        XCTAssertTrue(drop(deps(owned: 1)).failureText!.contains("REASSIGN OWNED"), "says what to do, and that the phone never does it")
        XCTAssertTrue(drop(deps(privileges: 2)).failureText!.contains("privileges on 2 objects"))
        XCTAssertTrue(drop(deps(sessions: 1)).failureText!.contains("1 open session"))
    }
    func testTheUsualUntouchableRolesAreNeverDropped() {
        for r in ["admin", "boss", "pg_monitor", "ghost"] { XCTAssertNotNil(drop(deps(r), role: r).failureText, r) }
    }
}

private extension Result where Success == RolePlan, Failure == RoleAdmin.Refusal {
    var failureText: String? { if case let .failure(.why(w)) = self { return w }; return nil }
}
