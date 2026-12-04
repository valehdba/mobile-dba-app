import Foundation
import OracleNIO

// F83: users and permissions for Oracle (the same idea as F30 for PostgreSQL). Create a user, change a password, lock or unlock an account, grant or revoke
// system privileges, roles and privileges on tables.
//
// Oracle differs from PostgreSQL in ways that shape this file:
//  * CREATE USER, ALTER USER, GRANT and REVOKE are DDL: each one COMMITS ON ITS OWN. There is no "all or nothing" and no dry run that rolls back. So the
//    statements run one by one, stop at the first failure, and the error says exactly which ones were already applied. The screen says so too.
//  * a password cannot be turned into a verifier on the phone (the 12c verifiers need the server's own algorithm), so it travels inside the statement, over the
//    connection the phone already uses (use TLS or Oracle native encryption). These statements do not stay in V$SQL (checked on Oracle 23ai), but an audit policy on CREATE USER or ALTER USER can record the statement text: check yours. It is shown as ******** in the preview
//    and never kept by the app.
//  * nothing here is sent as typed: names are checked against a small alphabet, upper-cased and double-quoted by one function, privileges come from fixed lists, and
//    object names come from the dictionary.
//
// What it will not do at all: touch SYS, SYSTEM or any Oracle-maintained account, the user the phone connects as, or a user that holds DBA or a power privilege;
// create a user with more than the quota and CREATE SESSION it was asked for; hand out DBA, an Oracle-maintained role that is not on a short list, a role (however
// indirectly) that holds a power privilege, any "ANY" privilege, ADMIN OPTION or GRANT OPTION; drop anything.

// MARK: - What is read

struct OraUser: Identifiable, Equatable, Sendable {
    let name: String
    let status: String                // OPEN, LOCKED, EXPIRED, EXPIRED & LOCKED, LOCKED(TIMED), ...
    let profile: String
    let defaultTablespace: String?
    let authentication: String        // PASSWORD, EXTERNAL, GLOBAL, NONE
    let created: Date?
    let expiry: Date?
    let lastLogin: Date?
    let maintained: Bool              // ORACLE_MAINTAINED = 'Y': created by Oracle itself
    var privileged: Bool = false      // holds DBA, or a privilege that is power over the database (see `OracleUserAdmin.isPowerPrivilege`)
    var id: String { name }
    var locked: Bool { status.contains("LOCKED") }
    var expired: Bool { status.hasPrefix("EXPIRED") }
    var open: Bool { status == "OPEN" }
}

struct OraRole: Identifiable, Equatable, Sendable {
    let name: String
    let maintained: Bool
    var privileged: Bool = false
    var id: String { name }
}

struct OraUserCatalog: Equatable, Sendable {
    let me: String
    let service: String
    let users: [OraUser]
    let roles: [OraRole]
    let tablespaces: [String]         // permanent ones a user may be given as default
    let profiles: [String]
}

struct OraRoleGrant: Equatable, Sendable { let role: String; let adminOption: Bool; let isDefault: Bool }
struct OraSysGrant: Equatable, Sendable { let privilege: String; let adminOption: Bool }
struct OraObjectGrant: Equatable, Sendable { let owner: String; let object: String; let privilege: String; let grantable: Bool }
struct OraQuota: Equatable, Sendable { let tablespace: String; let bytes: Int64; let maxBytes: Int64 }   // maxBytes -1: unlimited

/// What one user holds, directly. Privileges that arrive through a role are in that role's own entry (see `roles`).
struct OraUserAccess: Equatable, Sendable {
    let user: OraUser
    let roles: [OraRoleGrant]
    let systemPrivileges: [OraSysGrant]
    let objectPrivileges: [OraObjectGrant]
    let objectPrivilegesShown: Int    // the list is cut at this many
    let quotas: [OraQuota]
}

struct OraObject: Equatable, Identifiable, Sendable {
    let owner: String
    let name: String
    let type: String                  // TABLE or VIEW
    var id: String { owner + "." + name }
}

// MARK: - What can be asked for

/// The system privileges this app hands out: to log in and to make one's own objects. None of them is power over other people's data.
enum OraSystemPrivilege: String, CaseIterable, Sendable {
    case createSession = "CREATE SESSION", createTable = "CREATE TABLE", createView = "CREATE VIEW", createSequence = "CREATE SEQUENCE"
    case createProcedure = "CREATE PROCEDURE", createTrigger = "CREATE TRIGGER", createSynonym = "CREATE SYNONYM", createType = "CREATE TYPE"
}

enum OraObjectPrivilege: String, CaseIterable, Sendable { case select = "SELECT", insert = "INSERT", update = "UPDATE", delete = "DELETE" }

enum OraChange: Equatable, Sendable {
    /// The new user gets CREATE SESSION (so it can log in) and, when asked, a default tablespace with a quota in MB.
    case createUser(name: String, tablespace: String?, quotaMB: Int?, profile: String?)
    case setPassword(user: String)
    case setLocked(user: String, locked: Bool)
    case grantSystem([OraSystemPrivilege], to: String)
    case revokeSystem([OraSystemPrivilege], from: String)
    case grantRole(String, to: String)
    case revokeRole(String, from: String)
    case grantObject([OraObjectPrivilege], objects: [OraObject], to: String)
    case revokeObject([OraObjectPrivilege], objects: [OraObject], from: String)

    /// The user the change is about: the word to type to confirm.
    var subject: String {
        switch self {
        case let .createUser(name, _, _, _): return name
        case let .setPassword(u): return u
        case let .setLocked(u, _): return u
        case let .grantSystem(_, to): return to
        case let .revokeSystem(_, from): return from
        case let .grantRole(_, to): return to
        case let .revokeRole(_, from): return from
        case let .grantObject(_, _, to): return to
        case let .revokeObject(_, _, from): return from
        }
    }
}

// MARK: - The rules (pure)

enum OracleUserAdmin {
    static let minPasswordLength = 12
    static let maxObjectsPerChange = 200
    /// Oracle-maintained roles that are safe to hand out: they open a session or let a user build its own objects.
    static let grantableMaintainedRoles: Set<String> = ["CONNECT", "RESOURCE", "DB_DEVELOPER_ROLE", "SELECT_CATALOG_ROLE"]
    static let alwaysProtectedUsers: Set<String> = ["SYS", "SYSTEM", "PUBLIC", "SYSBACKUP", "SYSDG", "SYSKM", "SYSRAC", "AUDSYS", "ANONYMOUS", "XDB"]
    static let reservedNames: Set<String> = ["PUBLIC", "NONE", "DEFAULT", "ALL", "USER", "SYS", "SYSTEM"]

    enum Refusal: Error, Equatable { case why(String) }

    // MARK: quoting. The only way a name gets into SQL.

    static func quoteIdent(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    // MARK: names and passwords

    /// A name this app will create: letters, digits and _ $ #, starting with a letter, at most 30 bytes (every Oracle version accepts that). Stored upper-case,
    /// which is what Oracle does with an unquoted name, so `app_user` and `APP_USER` are the same user.
    static func normalizedName(_ typed: String) -> String { typed.trimmingCharacters(in: .whitespaces).uppercased() }

    static func nameProblem(_ typed: String) -> String? {
        let name = normalizedName(typed)
        if name.isEmpty { return "Give the user a name." }
        if name.utf8.count > 30 { return "A name can have at most 30 characters." }
        let scalars = Array(name.unicodeScalars)
        let letter = { (u: Unicode.Scalar) in u.value >= 65 && u.value <= 90 }
        let rest = { (u: Unicode.Scalar) in letter(u) || (u.value >= 48 && u.value <= 57) || u == "_" || u == "$" || u == "#" }
        if !letter(scalars[0]) || !scalars.allSatisfy(rest) { return "Use only letters, digits and _ $ #, and start with a letter." }
        if reservedNames.contains(name) || name.hasPrefix("ORA_") || name.hasPrefix("C##") { return "\"\(name)\" is reserved and cannot be a user name here." }
        return nil
    }

    static func passwordProblem(_ p: String) -> String? {
        if p.count < minPasswordLength { return "Use at least \(minPasswordLength) characters." }
        if p.count > 128 { return "Use at most 128 characters." }
        if !p.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) { return "Use only plain keyboard characters (no accents or emoji)." }
        if p.contains("\"") { return "A double quote cannot be used: it ends the password in the statement." }
        if p.first == " " || p.last == " " { return "The password cannot start or end with a space." }
        return nil
    }

    // MARK: what counts as power

    /// A system privilege that is power over the database or over other people's data. A user or role that holds one is never changed or handed out from the phone.
    static func isPowerPrivilege(_ privilege: String) -> Bool {
        let p = privilege.uppercased()
        if p.contains(" ANY ") || p.hasSuffix(" ANY") || p.hasPrefix("ANY ") { return true }
        let prefixes = ["CREATE USER", "ALTER USER", "DROP USER", "BECOME USER", "ALTER SYSTEM", "ALTER DATABASE", "SYSDBA", "SYSOPER", "SYSBACKUP", "SYSDG", "SYSKM", "SYSRAC",
                        "AUDIT SYSTEM", "ADMINISTER", "EXEMPT", "GRANT ", "RESTRICTED SESSION", "INHERIT ANY", "FLASHBACK ARCHIVE ADMINISTER", "UNLIMITED TABLESPACE",
                        "ALTER PROFILE", "DROP PROFILE", "CREATE PROFILE", "ALTER RESOURCE COST", "CREATE ROLE", "ALTER ROLE", "DROP ROLE"]
        return prefixes.contains { p.hasPrefix($0) }
    }

    /// Marks, for every user and role, whether it holds power directly or through the roles it was granted (any number of steps).
    /// `roleGrants` and `sysGrants` are keyed by grantee. An Oracle-maintained role is powerful unless it is on the short safe list.
    static func markPrivileged(users: [OraUser], roles: [OraRole], roleGrants: [String: [String]], sysGrants: [String: [String]]) -> (users: [OraUser], roles: [OraRole]) {
        let maintainedRoles = Set(roles.filter(\.maintained).map(\.name))
        var memo: [String: Bool] = [:]
        func power(_ grantee: String, _ seen: Set<String>) -> Bool {
            if let m = memo[grantee] { return m }
            if seen.contains(grantee) { return false }
            var result: Bool
            if grantee == "DBA" || grantee == "PDB_DBA" { result = true }
            else if maintainedRoles.contains(grantee) { result = !grantableMaintainedRoles.contains(grantee) }
            else {
                result = (sysGrants[grantee] ?? []).contains(where: isPowerPrivilege)
                if !result { result = (roleGrants[grantee] ?? []).contains { power($0, seen.union([grantee])) } }
            }
            memo[grantee] = result
            return result
        }
        var us = users, rs = roles
        for i in us.indices { us[i].privileged = us[i].maintained || alwaysProtectedUsers.contains(us[i].name) || power(us[i].name, []) }
        for i in rs.indices { rs[i].privileged = power(rs[i].name, []) }
        return (us, rs)
    }

    // MARK: the plan

    /// Turns a change into exact SQL and the checks that read the result back, or says why not. `password` is only for `createUser` and `setPassword`.
    static func plan(_ change: OraChange, catalog: OraUserCatalog, password: String? = nil) -> Result<RolePlan, Refusal> {
        func refuse(_ why: String) -> Result<RolePlan, Refusal> { .failure(.why(why)) }
        func find(_ name: String) -> OraUser? { catalog.users.first { $0.name == name } }

        func target(_ name: String) -> String? {
            guard let u = find(name) else { return "There is no user named \"\(name)\"." }
            if u.maintained || alwaysProtectedUsers.contains(name) { return "\"\(name)\" is an account Oracle provides. It is not changed from the phone." }
            if name == catalog.me { return "\"\(name)\" is the user this phone connects as: changing it here could lock the phone out." }
            if u.privileged { return "\"\(name)\" holds DBA or a power privilege (it can manage users or reach other people's data). It is not changed from the phone." }
            return nil
        }
        func grantable(_ role: String) -> String? {
            guard let r = catalog.roles.first(where: { $0.name == role }) else { return "There is no role named \"\(role)\"." }
            if r.privileged {
                return r.maintained ? "\"\(role)\" is an Oracle role with wide powers. Only \(grantableMaintainedRoles.sorted().joined(separator: ", ")) are handed out from the phone."
                                    : "\"\(role)\" holds DBA or a power privilege (directly or through another role). It is not handed out from the phone."
            }
            return nil
        }
        func usable(_ objects: [OraObject]) -> String? {
            if objects.isEmpty { return "Choose at least one table or view." }
            if objects.count > maxObjectsPerChange { return "At most \(maxObjectsPerChange) tables at a time." }
            for o in objects {
                if let owner = find(o.owner), owner.maintained || alwaysProtectedUsers.contains(o.owner) { return "\(o.id) belongs to an account Oracle provides. Access to it is not handed out from the phone." }
                if !["TABLE", "VIEW"].contains(o.type) { return "\(o.id) is a \(o.type.lowercased()): only tables and views are covered." }
            }
            return nil
        }

        // ---- the checks that read a user's state back (one row: ALLOWED, TOTAL) ----
        func lit(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
        func sysCheck(_ user: String, _ privileges: [OraSystemPrivilege], expect: Bool) -> RoleCheck {
            let list = privileges.map { lit($0.rawValue) }.joined(separator: ", ")
            // direct, through a role granted to the user (one step) and through PUBLIC
            let sql = """
            SELECT COUNT(DISTINCT p.privilege) AS ALLOWED, \(privileges.count) AS TOTAL FROM dba_sys_privs p
             WHERE p.privilege IN (\(list)) AND (p.grantee = \(lit(user)) OR p.grantee = 'PUBLIC'
                OR p.grantee IN (SELECT granted_role FROM dba_role_privs WHERE grantee = \(lit(user))))
            """
            return RoleCheck(label: "\(user) holds \(privileges.map(\.rawValue).joined(separator: ", "))", sql: sql, expectAllowed: expect)
        }
        func roleCheck(_ user: String, _ role: String, expect: Bool) -> RoleCheck {
            RoleCheck(label: "\(user) has the role \(role)", sql: "SELECT COUNT(*) AS ALLOWED, 1 AS TOTAL FROM dba_role_privs WHERE grantee = \(lit(user)) AND granted_role = \(lit(role))", expectAllowed: expect)
        }
        func objectCheck(_ user: String, _ privileges: [OraObjectPrivilege], _ objects: [OraObject], expect: Bool) -> RoleCheck {
            let owners = Set(objects.map(\.owner)).map(lit).joined(separator: ", ")
            let names = objects.map { lit($0.owner + "." + $0.name) }.joined(separator: ", ")
            let list = privileges.map { lit($0.rawValue) }.joined(separator: ", ")
            // objects that carry every privilege asked for, directly or through PUBLIC
            let sql = """
            SELECT COUNT(*) AS ALLOWED, \(objects.count) AS TOTAL FROM (
              SELECT owner, table_name FROM dba_tab_privs WHERE owner IN (\(owners)) AND owner || '.' || table_name IN (\(names))
                 AND privilege IN (\(list)) AND grantee IN (\(lit(user)), 'PUBLIC')
               GROUP BY owner, table_name HAVING COUNT(DISTINCT privilege) = \(expect ? privileges.count : 1))
            """
            return RoleCheck(label: "\(user) has \(privileges.map(\.rawValue).joined(separator: ", ")) on", sql: sql, expectAllowed: expect)
        }
        func statements(_ privileges: [String], _ verb: String, _ preposition: String, _ objects: [OraObject], _ who: String) -> [RoleStatement] {
            objects.map { o in
                let s = "\(verb) \(privileges.joined(separator: ", ")) ON \(quoteIdent(o.owner)).\(quoteIdent(o.name)) \(preposition) \(quoteIdent(who))"
                return RoleStatement(display: s, sql: s)
            }
        }

        switch change {
        case let .createUser(rawName, tablespace, quotaMB, profile):
            let name = normalizedName(rawName)
            if let p = nameProblem(rawName) { return refuse(p) }
            if find(name) != nil { return refuse("A user named \"\(name)\" already exists.") }
            if catalog.roles.contains(where: { $0.name == name }) { return refuse("\"\(name)\" is the name of a role.") }
            guard let password else { return refuse("A password is needed for a new user.") }
            if let p = passwordProblem(password) { return refuse(p) }
            if let ts = tablespace, !catalog.tablespaces.contains(ts) { return refuse("There is no tablespace \"\(ts)\" a user can be given.") }
            if let q = quotaMB, !(1 ... 1_048_576).contains(q) { return refuse("The quota must be between 1 MB and 1,048,576 MB.") }
            if quotaMB != nil, tablespace == nil { return refuse("A quota needs a tablespace.") }
            if let pr = profile, !catalog.profiles.contains(pr) { return refuse("There is no profile \"\(pr)\".") }
            var create = "CREATE USER \(quoteIdent(name)) IDENTIFIED BY "
            var shown = create + "********"
            create += "\"" + password + "\""
            var tail = ""
            if let ts = tablespace { tail += " DEFAULT TABLESPACE \(quoteIdent(ts))" }
            if let q = quotaMB, let ts = tablespace { tail += " QUOTA \(q)M ON \(quoteIdent(ts))" }
            if let pr = profile { tail += " PROFILE \(quoteIdent(pr))" }
            create += tail; shown += tail
            let grant = "GRANT CREATE SESSION TO \(quoteIdent(name))"
            var warnings = ["Oracle commits each statement as it runs: there is no rollback. If one fails, the ones before it stay applied (the message says which).",
                            "The password is sent inside the statement, so use TLS or Oracle native encryption. The statement does not stay in V$SQL, but an audit policy on CREATE USER / ALTER USER may record its text. This app does not keep the password."]
            if tablespace == nil { warnings.append("No default tablespace: the user gets the database default and no quota, so it cannot create tables until given one.") }
            return .success(RolePlan(title: "Create user \(name)", confirmWord: name,
                                     statements: [RoleStatement(display: shown, sql: create), RoleStatement(display: grant, sql: grant)],
                                     checks: [RoleCheck(label: "\(name) exists and its account is open", sql: "SELECT COUNT(*) AS ALLOWED, 1 AS TOTAL FROM dba_users WHERE username = \(lit(name)) AND account_status = 'OPEN'", expectAllowed: true),
                                              sysCheck(name, [.createSession], expect: true)],
                                     warnings: warnings))

        case let .setPassword(user):
            if let why = target(user) { return refuse(why) }
            guard let password else { return refuse("A password is needed.") }
            if let p = passwordProblem(password) { return refuse(p) }
            let sql = "ALTER USER \(quoteIdent(user)) IDENTIFIED BY \"\(password)\""
            let shown = "ALTER USER \(quoteIdent(user)) IDENTIFIED BY ********"
            return .success(RolePlan(title: "New password for \(user)", confirmWord: user, statements: [RoleStatement(display: shown, sql: sql)],
                                     checks: [RoleCheck(label: "\(user) exists", sql: "SELECT COUNT(*) AS ALLOWED, 1 AS TOTAL FROM dba_users WHERE username = \(lit(user))", expectAllowed: true)],
                                     warnings: ["The password is sent inside the statement, so use TLS or Oracle native encryption. The statement does not stay in V$SQL, but an audit policy on CREATE USER / ALTER USER may record its text. This app does not keep the password.",
                                                "Sessions the user already has stay open with the old password until they end."]))

        case let .setLocked(user, locked):
            if let why = target(user) { return refuse(why) }
            if let u = find(user), locked == u.locked { return refuse(locked ? "\"\(user)\" is already locked." : "\"\(user)\" is not locked.") }
            let s = "ALTER USER \(quoteIdent(user)) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"
            let check = RoleCheck(label: locked ? "\(user) is locked" : "\(user) can log in again (not locked)",
                                  sql: "SELECT COUNT(*) AS ALLOWED, 1 AS TOTAL FROM dba_users WHERE username = \(lit(user)) AND account_status \(locked ? "LIKE '%LOCKED%'" : "NOT LIKE '%LOCKED%'")", expectAllowed: true)
            return .success(RolePlan(title: locked ? "Lock \(user)" : "Unlock \(user)", confirmWord: user, statements: [RoleStatement(display: s, sql: s)], checks: [check],
                                     warnings: locked ? ["A lock stops new logins. Sessions the user already has stay open: end them in the session list if needed."] : []))

        case let .grantSystem(privileges, to):
            if let why = target(to) { return refuse(why) }
            if privileges.isEmpty { return refuse("Choose at least one privilege.") }
            let list = privileges.map(\.rawValue).joined(separator: ", ")
            let s = "GRANT \(list) TO \(quoteIdent(to))"
            return .success(RolePlan(title: "Grant \(list) to \(to)", confirmWord: to, statements: [RoleStatement(display: s, sql: s)], checks: [sysCheck(to, privileges, expect: true)],
                                     warnings: ["Oracle commits this statement as it runs: there is no rollback."]))

        case let .revokeSystem(privileges, from):
            if let why = target(from) { return refuse(why) }
            if privileges.isEmpty { return refuse("Choose at least one privilege.") }
            let list = privileges.map(\.rawValue).joined(separator: ", ")
            let s = "REVOKE \(list) FROM \(quoteIdent(from))"
            var warnings = ["Oracle commits this statement as it runs: there is no rollback."]
            if privileges.contains(.createSession) { warnings.append("Without CREATE SESSION the user can no longer log in (unless a role or PUBLIC gives it).") }
            return .success(RolePlan(title: "Revoke \(list) from \(from)", confirmWord: from, statements: [RoleStatement(display: s, sql: s)], checks: [sysCheck(from, privileges, expect: false)], warnings: warnings))

        case let .grantRole(role, to):
            if let why = target(to) { return refuse(why) }
            if let why = grantable(role) { return refuse(why) }
            let s = "GRANT \(quoteIdent(role)) TO \(quoteIdent(to))"
            return .success(RolePlan(title: "Give \(to) the role \(role)", confirmWord: to, statements: [RoleStatement(display: s, sql: s)], checks: [roleCheck(to, role, expect: true)],
                                     warnings: ["Oracle commits this statement as it runs: there is no rollback. Everything the role holds, including what is added to it later, now applies to \(to)."]))

        case let .revokeRole(role, from):
            if let why = target(from) { return refuse(why) }
            guard catalog.roles.contains(where: { $0.name == role }) else { return refuse("There is no role named \"\(role)\".") }
            let s = "REVOKE \(quoteIdent(role)) FROM \(quoteIdent(from))"
            return .success(RolePlan(title: "Take the role \(role) from \(from)", confirmWord: from, statements: [RoleStatement(display: s, sql: s)], checks: [roleCheck(from, role, expect: false)],
                                     warnings: ["Oracle commits this statement as it runs: there is no rollback."]))

        case let .grantObject(privileges, objects, to):
            if let why = target(to) { return refuse(why) }
            if privileges.isEmpty { return refuse("Choose at least one privilege.") }
            if let why = usable(objects) { return refuse(why) }
            let sts = statements(privileges.map(\.rawValue), "GRANT", "TO", objects, to)
            let w = ["Oracle commits each statement as it runs: there is no rollback. If one fails, the ones before it stay applied (the message says which)."]
            return .success(RolePlan(title: "Grant \(privileges.map(\.rawValue).joined(separator: ", ")) to \(to)", confirmWord: to, statements: sts, checks: [objectCheck(to, privileges, objects, expect: true)], warnings: w))

        case let .revokeObject(privileges, objects, from):
            if let why = target(from) { return refuse(why) }
            if privileges.isEmpty { return refuse("Choose at least one privilege.") }
            if let why = usable(objects) { return refuse(why) }
            let sts = statements(privileges.map(\.rawValue), "REVOKE", "FROM", objects, from)
            var w = ["Oracle commits each statement as it runs: there is no rollback. If one fails, the ones before it stay applied (the message says which)."]
            w.append("A privilege that PUBLIC or a role also gives stays in force: the check below says so.")
            return .success(RolePlan(title: "Revoke \(privileges.map(\.rawValue).joined(separator: ", ")) from \(from)", confirmWord: from, statements: sts, checks: [objectCheck(from, privileges, objects, expect: false)], warnings: w))
        }
    }
}

// MARK: - Queries

extension OracleDirect {
    /// A statement with its values as bind variables: `stmt("... WHERE grantee = \(name)")` never puts the name into the SQL text.
    static func stmt(_ s: OracleStatement) -> OracleStatement { s }

    static func rows(_ conn: OracleConnection, _ statement: OracleStatement) async throws -> [OracleRandomAccessRow] {
        var out: [OracleRandomAccessRow] = []
        for try await row in try await conn.execute(statement, logger: logger) { out.append(row.makeRandomAccess()) }
        return out
    }

    static let userAdminGrantHint = "This Oracle user cannot read what Users needs. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;  "
        + "and, to change users, CREATE USER, ALTER USER, GRANT ANY PRIVILEGE and GRANT ANY ROLE (or a role that holds them)."

    static func userCatalog(_ db: DirectDatabase, password: String) async throws -> OraUserCatalog {
        do {
            return try await withConnection(db, password: password) { conn in
                let me = (try await rows(conn, "SELECT SYS_CONTEXT('USERENV', 'SESSION_USER') AS V FROM dual").first.flatMap { try? $0["V"].decode(String.self) }) ?? db.username.uppercased()
                let service = (try await rows(conn, "SELECT SYS_CONTEXT('USERENV', 'CON_NAME') AS V FROM dual").first.flatMap { try? $0["V"].decode(String.self) }) ?? db.database
                var users: [OraUser] = try await rows(conn, """
                SELECT username AS NAME, account_status AS STATUS, profile AS PROFILE, default_tablespace AS TS, authentication_type AS AUTH,
                       created AS CREATED, expiry_date AS EXPIRY, last_login AS LAST_LOGIN, oracle_maintained AS MAINT FROM dba_users ORDER BY username
                """).compactMap { r in
                    guard let n = try? r["NAME"].decode(String.self), let st = try? r["STATUS"].decode(String.self) else { return nil }
                    return OraUser(name: n, status: st, profile: (try? r["PROFILE"].decode(String.self)) ?? "DEFAULT", defaultTablespace: (try? r["TS"].decode(String?.self)) ?? nil,
                                   authentication: (try? r["AUTH"].decode(String.self)) ?? "PASSWORD", created: (try? r["CREATED"].decode(Date?.self)) ?? nil,
                                   expiry: (try? r["EXPIRY"].decode(Date?.self)) ?? nil, lastLogin: (try? r["LAST_LOGIN"].decode(Date?.self)) ?? nil,
                                   maintained: ((try? r["MAINT"].decode(String.self)) ?? "N") == "Y")
                }
                var roles: [OraRole] = try await rows(conn, "SELECT role AS NAME, oracle_maintained AS MAINT FROM dba_roles ORDER BY role").compactMap { r in
                    guard let n = try? r["NAME"].decode(String.self) else { return nil }
                    return OraRole(name: n, maintained: ((try? r["MAINT"].decode(String.self)) ?? "N") == "Y")
                }
                // what the users and roles made here hold directly (what Oracle's own accounts hold is not read: it is judged by name)
                var roleGrants: [String: [String]] = [:], sysGrants: [String: [String]] = [:]
                for r in try await rows(conn, """
                SELECT grantee AS G, granted_role AS R FROM dba_role_privs WHERE grantee IN
                  (SELECT username FROM dba_users WHERE oracle_maintained = 'N' UNION ALL SELECT role FROM dba_roles WHERE oracle_maintained = 'N')
                """) { if let g = try? r["G"].decode(String.self), let x = try? r["R"].decode(String.self) { roleGrants[g, default: []].append(x) } }
                for r in try await rows(conn, """
                SELECT grantee AS G, privilege AS P FROM dba_sys_privs WHERE grantee IN
                  (SELECT username FROM dba_users WHERE oracle_maintained = 'N' UNION ALL SELECT role FROM dba_roles WHERE oracle_maintained = 'N')
                """) { if let g = try? r["G"].decode(String.self), let x = try? r["P"].decode(String.self) { sysGrants[g, default: []].append(x) } }
                (users, roles) = OracleUserAdmin.markPrivileged(users: users, roles: roles, roleGrants: roleGrants, sysGrants: sysGrants)
                let spaces = try await rows(conn, "SELECT tablespace_name AS N FROM dba_tablespaces WHERE contents = 'PERMANENT' AND status = 'ONLINE' ORDER BY 1").compactMap { try? $0["N"].decode(String.self) }
                let profiles = try await rows(conn, "SELECT DISTINCT profile AS N FROM dba_profiles ORDER BY 1").compactMap { try? $0["N"].decode(String.self) }
                return OraUserCatalog(me: me, service: service, users: users, roles: roles, tablespaces: spaces, profiles: profiles)
            }
        } catch where isMissingPrivilege(error) { throw BackendError.invalid(userAdminGrantHint) }
    }

    static func userAccess(_ db: DirectDatabase, password: String, user name: String) async throws -> OraUserAccess {
        do {
            return try await withConnection(db, password: password) { conn in
                let catalogUsers = try await userCatalog(on: conn)
                guard let user = catalogUsers.first(where: { $0.name == name }) else { throw BackendError.invalid("There is no user named \"\(name)\".") }
                let roles: [OraRoleGrant] = try await rows(conn, stmt("SELECT granted_role AS R, admin_option AS A, default_role AS D FROM dba_role_privs WHERE grantee = \(name) ORDER BY 1")).compactMap { r in
                    guard let x = try? r["R"].decode(String.self) else { return nil }
                    return OraRoleGrant(role: x, adminOption: ((try? r["A"].decode(String.self)) ?? "NO") == "YES", isDefault: ((try? r["D"].decode(String.self)) ?? "YES") == "YES")
                }
                let sys: [OraSysGrant] = try await rows(conn, stmt("SELECT privilege AS P, admin_option AS A FROM dba_sys_privs WHERE grantee = \(name) ORDER BY 1")).compactMap { r in
                    guard let x = try? r["P"].decode(String.self) else { return nil }
                    return OraSysGrant(privilege: x, adminOption: ((try? r["A"].decode(String.self)) ?? "NO") == "YES")
                }
                let limit = 200
                let objs: [OraObjectGrant] = try await rows(conn, stmt("SELECT owner AS O, table_name AS T, privilege AS P, grantable AS G FROM dba_tab_privs WHERE grantee = \(name) ORDER BY owner, table_name, privilege FETCH FIRST \(unescaped: String(limit + 1)) ROWS ONLY")).compactMap { r in
                    guard let o = try? r["O"].decode(String.self), let t = try? r["T"].decode(String.self), let p = try? r["P"].decode(String.self) else { return nil }
                    return OraObjectGrant(owner: o, object: t, privilege: p, grantable: ((try? r["G"].decode(String.self)) ?? "NO") == "YES")
                }
                let quotas: [OraQuota] = try await rows(conn, stmt("SELECT tablespace_name AS T, bytes AS B, max_bytes AS M FROM dba_ts_quotas WHERE username = \(name) ORDER BY 1")).compactMap { r in
                    guard let t = try? r["T"].decode(String.self) else { return nil }
                    return OraQuota(tablespace: t, bytes: (try? r["B"].decode(Int64.self)) ?? 0, maxBytes: (try? r["M"].decode(Int64.self)) ?? 0)
                }
                return OraUserAccess(user: user, roles: roles, systemPrivileges: sys, objectPrivileges: Array(objs.prefix(limit)), objectPrivilegesShown: limit, quotas: quotas)
            }
        } catch where isMissingPrivilege(error) { throw BackendError.invalid(userAdminGrantHint) }
    }

    /// The users, as `userCatalog` reads them, on a connection that is already open (for the detail view).
    static func userCatalog(on conn: OracleConnection) async throws -> [OraUser] {
        var users: [OraUser] = try await rows(conn, """
        SELECT username AS NAME, account_status AS STATUS, profile AS PROFILE, default_tablespace AS TS, authentication_type AS AUTH,
               created AS CREATED, expiry_date AS EXPIRY, last_login AS LAST_LOGIN, oracle_maintained AS MAINT FROM dba_users
        """).compactMap { r in
            guard let n = try? r["NAME"].decode(String.self), let st = try? r["STATUS"].decode(String.self) else { return nil }
            return OraUser(name: n, status: st, profile: (try? r["PROFILE"].decode(String.self)) ?? "DEFAULT", defaultTablespace: (try? r["TS"].decode(String?.self)) ?? nil,
                           authentication: (try? r["AUTH"].decode(String.self)) ?? "PASSWORD", created: (try? r["CREATED"].decode(Date?.self)) ?? nil,
                           expiry: (try? r["EXPIRY"].decode(Date?.self)) ?? nil, lastLogin: (try? r["LAST_LOGIN"].decode(Date?.self)) ?? nil,
                           maintained: ((try? r["MAINT"].decode(String.self)) ?? "N") == "Y")
        }
        let roles: [OraRole] = try await rows(conn, "SELECT role AS NAME, oracle_maintained AS MAINT FROM dba_roles").compactMap { r in
            guard let n = try? r["NAME"].decode(String.self) else { return nil }
            return OraRole(name: n, maintained: ((try? r["MAINT"].decode(String.self)) ?? "N") == "Y")
        }
        var roleGrants: [String: [String]] = [:], sysGrants: [String: [String]] = [:]
        for r in try await rows(conn, "SELECT grantee AS G, granted_role AS R FROM dba_role_privs WHERE grantee IN (SELECT username FROM dba_users WHERE oracle_maintained = 'N' UNION ALL SELECT role FROM dba_roles WHERE oracle_maintained = 'N')") {
            if let g = try? r["G"].decode(String.self), let x = try? r["R"].decode(String.self) { roleGrants[g, default: []].append(x) }
        }
        for r in try await rows(conn, "SELECT grantee AS G, privilege AS P FROM dba_sys_privs WHERE grantee IN (SELECT username FROM dba_users WHERE oracle_maintained = 'N' UNION ALL SELECT role FROM dba_roles WHERE oracle_maintained = 'N')") {
            if let g = try? r["G"].decode(String.self), let x = try? r["P"].decode(String.self) { sysGrants[g, default: []].append(x) }
        }
        users = OracleUserAdmin.markPrivileged(users: users, roles: roles, roleGrants: roleGrants, sysGrants: sysGrants).users
        return users
    }

    /// The tables and views of one schema (cut at 300), for the grant screen.
    static func schemaObjects(_ db: DirectDatabase, password: String, owner: String) async throws -> [OraObject] {
        do {
            return try await withConnection(db, password: password) { conn in
                try await rows(conn, stmt("SELECT owner AS O, object_name AS N, object_type AS T FROM dba_objects WHERE owner = \(owner) AND object_type IN ('TABLE', 'VIEW') AND object_name NOT LIKE 'BIN$%' ORDER BY object_name FETCH FIRST 300 ROWS ONLY")).compactMap { r in
                    guard let o = try? r["O"].decode(String.self), let n = try? r["N"].decode(String.self), let t = try? r["T"].decode(String.self) else { return nil }
                    return OraObject(owner: o, name: n, type: t)
                }
            }
        } catch where isMissingPrivilege(error) { throw BackendError.invalid(userAdminGrantHint) }
    }

    /// Runs the statements one by one (each commits itself: Oracle has no transactional DDL), then reads the checks back. A failure stops the run and says what was already applied.
    static func applyUserChange(_ db: DirectDatabase, password: String, statements: [RoleStatement], checks: [RoleCheck]) async throws -> RoleOutcome {
        try await withConnection(db, password: password) { conn in
            _ = try? await rows(conn, "ALTER SESSION SET ddl_lock_timeout = 5")
            var applied: [String] = []
            for s in statements {
                do { _ = try await rows(conn, s.sql) }
                catch {
                    let done = applied.isEmpty ? "Nothing was changed." : "Already applied (Oracle commits each statement, so these stay):\n" + applied.map { "  " + $0 }.joined(separator: "\n")
                    throw BackendError.invalid("\(DirectErrors.describe(error))\n\nFailed: \(s.display)\n\(done)")
                }
                applied.append(s.display)
            }
            var results: [RoleCheckResult] = []
            for c in checks {
                let row = try? await rows(conn, c.sql).first
                results.append(RoleCheckResult(label: c.label, allowed: (try? row?["ALLOWED"].decode(Int.self)) ?? 0, total: (try? row?["TOTAL"].decode(Int.self)) ?? 0,
                                               expectAllowed: c.expectAllowed, allowEmpty: c.allowEmpty))
            }
            return RoleOutcome(dryRun: false, checks: results)
        }
    }
}
