import CommonCrypto
import CryptoKit
import Foundation
import PostgresNIO

// F30: users and permissions (PostgreSQL). Create a user, change a password, lock or unlock a login, grant or revoke privileges and role membership.
//
// This is the first part of the app that CHANGES who may do what, so it is built to be hard to misuse:
//  * off by default per database (`allowAdmin`), PostgreSQL only;
//  * nothing is sent as typed: a change becomes exact SQL (identifiers quoted by one function, no free text reaches the server), which is shown in full
//    before anything runs; the password is shown as ******** in that preview;
//  * the password is turned into a SCRAM-SHA-256 verifier ON THE PHONE, so the clear text never reaches the server, its logs or `pg_stat_statements`;
//  * a typed confirmation, then Face ID, then ONE transaction (all statements or none), with a dry run that rolls back;
//  * what it will not do at all: touch a superuser, a `pg_*` role or the user the phone connects as; create a superuser or any user with special
//    attributes; make anyone a member of a role that could be used to become a superuser; drop anything but a user that owns nothing and holds
//    nothing (F46: and then only with the typed words "drop <name>" and Face ID; never REASSIGN or DROP OWNED).
// Afterwards, inside the same transaction and before it is committed, the effective privilege is read back, so a revoke that PUBLIC or another role
// still allows is reported as such instead of "done".

// MARK: - What is read

struct PGRole: Identifiable, Equatable, Sendable {
    let name: String
    let canLogin: Bool
    let superuser: Bool
    let createRole: Bool
    let createDb: Bool
    let replication: Bool
    let bypassRLS: Bool
    let inherits: Bool
    let connectionLimit: Int          // -1: no limit
    let validUntil: Date?
    let memberOf: [String]
    let members: [String]
    var id: String { name }
    var isSystem: Bool { name.lowercased().hasPrefix("pg_") }
    /// A role the phone refuses to change or to hand out.
    var isPrivileged: Bool { superuser || createRole }
}

struct PGRoleCatalog: Equatable, Sendable {
    let me: String                    // the user the phone connects as
    let database: String
    let roles: [PGRole]
    let schemas: [String]             // user schemas of this database
}

struct PGSchemaAccess: Equatable, Identifiable, Sendable {
    let schema: String
    let usage: Bool
    let create: Bool
    let tables: Int
    let canSelect: Int, canInsert: Int, canUpdate: Int, canDelete: Int
    var id: String { schema }
}

/// What a role may do in this database, counting what it gets through PUBLIC and through the roles it belongs to.
struct PGRoleAccess: Equatable, Sendable {
    let role: PGRole
    let connect: Bool, createInDatabase: Bool, temporary: Bool
    let schemas: [PGSchemaAccess]
}

/// F46: what a user still owns or holds in this database, and its open sessions. A user that owns nothing and holds nothing can be dropped without throwing
/// anything away; anything else is refused with the list.
struct PGRoleDependencies: Equatable, Sendable {
    let role: String
    let owned: Int
    let ownedSamples: [String]
    let privileges: Int
    let sessions: Int
    var privilegesChecked = true        // false when only the catalogs could be counted: the grants a user holds are then not known
}

// MARK: - What can be asked for

enum RolePrivilege: String, CaseIterable, Sendable {
    case connect = "CONNECT", temporary = "TEMPORARY", usage = "USAGE", create = "CREATE"
    case select = "SELECT", insert = "INSERT", update = "UPDATE", delete = "DELETE"
}

enum RoleObject: Equatable, Sendable {
    case database
    case schema(String)
    case tablesInSchema(String)

    var allowed: [RolePrivilege] {
        switch self {
        case .database: return [.connect, .temporary, .create]
        case .schema: return [.usage, .create]
        case .tablesInSchema: return [.select, .insert, .update, .delete]
        }
    }
}

enum RoleChange: Equatable, Sendable {
    case createUser(name: String, login: Bool, connectionLimit: Int?, validUntil: Date?, memberOf: [String])
    case setPassword(role: String)
    case setLogin(role: String, allowed: Bool)
    case grant([RolePrivilege], on: RoleObject, to: String)
    case revoke([RolePrivilege], on: RoleObject, from: String)
    case grantRole(String, to: String)
    case revokeRole(String, from: String)
    /// F46: what tables made LATER by `owner` in a schema give to a role (ALTER DEFAULT PRIVILEGES). Existing tables are not touched.
    case defaultGrant([RolePrivilege], inSchema: String, owner: String, to: String)
    case defaultRevoke([RolePrivilege], inSchema: String, owner: String, from: String)
    /// F46: drop a user that owns nothing and holds nothing here (checked first, see `PGRoleDependencies`).
    case dropUser(role: String)

    /// The role this change is about: the word the user types to confirm.
    var subject: String {
        switch self {
        case let .createUser(name, _, _, _, _): return name
        case let .setPassword(role): return role
        case let .setLogin(role, _): return role
        case let .grant(_, _, to): return to
        case let .revoke(_, _, from): return from
        case let .grantRole(_, to): return to
        case let .revokeRole(_, from): return from
        case let .defaultGrant(_, _, _, to): return to
        case let .defaultRevoke(_, _, _, from): return from
        case let .dropUser(role): return role
        }
    }
}

/// One statement: `display` is what the user reads (a password is hidden), `sql` is what is sent.
struct RoleStatement: Equatable, Sendable {
    let display: String
    let sql: String
}

/// A question asked after the statements, inside the same transaction: how much of this is now allowed?
struct RoleCheck: Equatable, Sendable {
    let label: String
    let sql: String                   // one row: allowed int, total int
    let expectAllowed: Bool
    var allowEmpty = false            // a check over "all tables of a schema": a schema with none has nothing to cover, which is not a failure
}

struct RoleCheckResult: Equatable, Sendable {
    let label: String
    let allowed: Int
    let total: Int
    let expectAllowed: Bool
    var allowEmpty = false
    /// What was wanted is what is true.
    var met: Bool { expectAllowed ? ((total > 0 || allowEmpty) && allowed == total) : allowed == 0 }
}

struct RolePlan: Equatable, Sendable {
    let title: String
    let confirmWord: String
    let statements: [RoleStatement]
    let checks: [RoleCheck]
    let warnings: [String]
}

struct RoleOutcome: Equatable, Sendable {
    let dryRun: Bool
    let checks: [RoleCheckResult]
}

// MARK: - The rules (pure)

enum RoleAdmin {
    static let minPasswordLength = 12
    /// Predefined roles that give a way to run programs or write files on the server: handing them out is handing out the machine.
    static let dangerousPredefined: Set<String> = ["pg_execute_server_program", "pg_write_server_files", "pg_read_server_files"]
    static let reservedNames: Set<String> = ["public", "none", "current_user", "current_role", "session_user", "user"]

    // MARK: quoting. The only two ways a name or a value gets into SQL.

    static func quoteIdent(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    static func quoteLiteral(_ s: String) -> String {
        s.contains("\\") ? "E'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
                         : "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }

    // MARK: names and passwords

    /// A name this app will create: letters, digits and underscores, not starting with a digit, at most 63 bytes. (PostgreSQL allows more; a small
    /// alphabet keeps every name unambiguous on a phone keyboard and out of quoting trouble.)
    static func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return "Give the user a name." }
        if name.utf8.count > 63 { return "A name can have at most 63 characters." }
        let scalars = Array(name.unicodeScalars)
        let first = scalars[0]
        let letter = { (u: Unicode.Scalar) in (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122) || u == "_" }
        let digit = { (u: Unicode.Scalar) in u.value >= 48 && u.value <= 57 }
        if !letter(first) || !scalars.allSatisfy({ letter($0) || digit($0) }) {
            return "Use only letters, digits and underscores, and start with a letter or underscore."
        }
        if name.lowercased().hasPrefix("pg_") { return "Names starting with pg_ are reserved by PostgreSQL." }
        if reservedNames.contains(name.lowercased()) { return "\"\(name)\" is a reserved word and cannot be a user name." }
        return nil
    }

    static func passwordProblem(_ p: String) -> String? {
        if p.count < minPasswordLength { return "Use at least \(minPasswordLength) characters." }
        if p.count > 256 { return "Use at most 256 characters." }
        if !p.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) {
            return "Use only plain keyboard characters (no accents or emoji): the phone prepares the password for PostgreSQL itself and only plain characters are the same everywhere."
        }
        return nil
    }

    /// A random password from letters and digits (no look-alikes, no symbols that are awkward to type on another device).
    static func generatePassword(length: Int = 24) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var out = ""
        while out.count < length {
            var b = [UInt8](repeating: 0, count: 64)
            guard SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess else { break }
            for x in b where out.count < length && Int(x) < 256 - (256 % alphabet.count) { out.append(alphabet[Int(x) % alphabet.count]) }
        }
        return out
    }

    // MARK: SCRAM-SHA-256 verifier (RFC 5802 / 7677, as PostgreSQL stores it)

    /// `SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>`. The server can check a login against this but cannot recover the password, and
    /// the clear text is never sent. The password must be plain ASCII (checked by `passwordProblem`), so SASLprep is the identity.
    static func scramVerifier(password: String, salt: Data? = nil, iterations: Int = 4096) -> String? {
        var saltData = salt ?? Data()
        if salt == nil {
            var b = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess else { return nil }
            saltData = Data(b)
        }
        let salted = Transfer.pbkdf2(password, salt: saltData, rounds: iterations, length: 32)
        let key = SymmetricKey(data: salted)
        let clientKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: key))
        let storedKey = Data(SHA256.hash(data: clientKey))
        let serverKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: key))
        return "SCRAM-SHA-256$\(iterations):\(saltData.base64EncodedString())$\(storedKey.base64EncodedString()):\(serverKey.base64EncodedString())"
    }

    // MARK: planning

    enum Refusal: Error, Equatable { case why(String) }

    /// Turns a change into exact SQL and the checks that read the result back, or says why not. `password` is only for `createUser` and `setPassword`.
    static func plan(_ change: RoleChange, catalog: PGRoleCatalog, password: String? = nil, now: Date = Date(), dependencies: PGRoleDependencies? = nil) -> Result<RolePlan, Refusal> {
        func refuse(_ why: String) -> Result<RolePlan, Refusal> { .failure(.why(why)) }
        func find(_ name: String) -> PGRole? { catalog.roles.first { $0.name == name } }

        /// The user a change is about must exist and must be one this app is willing to touch.
        func target(_ name: String) -> String? {
            guard let r = find(name) else { return "There is no user named \"\(name)\"." }
            if r.isSystem { return "\"\(name)\" is a role PostgreSQL provides. It is not changed from the phone." }
            if r.superuser { return "\"\(name)\" is a superuser. Superusers are not changed from the phone." }
            if r.createRole { return "\"\(name)\" can create and change other users. It is not changed from the phone." }
            if name == catalog.me { return "\"\(name)\" is the user this phone connects as: changing it here could lock the phone out." }
            return nil
        }
        /// A role that may be handed out by membership. Membership is inherited: a role that belongs to a superuser, to a user manager or to one of the roles that
        /// reach the server's files or programs hands out the same power, however many steps away, so the whole chain above it is checked.
        func grantable(_ name: String) -> String? {
            if dangerousPredefined.contains(name.lowercased()) { return "\"\(name)\" gives access to the server's files or programs. It is not handed out from the phone." }
            guard find(name) != nil else { return "There is no role named \"\(name)\"." }
            var seen: Set<String> = [], queue = [name]
            while let current = queue.first {
                queue.removeFirst()
                guard seen.insert(current).inserted, let r = find(current) else { continue }
                let via = current == name ? "" : " through \"\(current)\""
                if r.superuser { return "\"\(name)\" is a superuser" + (current == name ? "" : " (it belongs to the superuser \"\(current)\")") + ": anyone who belongs to it can become one. It is not handed out from the phone." }
                if r.createRole { return "\"\(name)\" can create and change other users\(via), which is a way to a superuser. It is not handed out from the phone." }
                if let d = r.memberOf.first(where: { dangerousPredefined.contains($0.lowercased()) }) { return "\"\(name)\" gives access to the server's files or programs\(via) (it belongs to \"\(d)\"). It is not handed out from the phone." }
                queue += r.memberOf
            }
            return nil
        }
        func privilegeProblem(_ privs: [RolePrivilege], _ object: RoleObject) -> String? {
            if privs.isEmpty { return "Pick at least one privilege." }
            if let bad = privs.first(where: { !object.allowed.contains($0) }) { return "\(bad.rawValue) does not apply here." }
            return nil
        }
        func objectProblem(_ object: RoleObject) -> String? {
            switch object {
            case .database: return nil
            case let .schema(s), let .tablesInSchema(s): return catalog.schemas.contains(s) ? nil : "There is no schema named \"\(s)\"."
            }
        }
        func clause(_ object: RoleObject) -> String {
            switch object {
            case .database: return "ON DATABASE \(quoteIdent(catalog.database))"
            case let .schema(s): return "ON SCHEMA \(quoteIdent(s))"
            case let .tablesInSchema(s): return "ON ALL TABLES IN SCHEMA \(quoteIdent(s))"
            }
        }
        func describe(_ object: RoleObject) -> String {
            switch object {
            case .database: return "database \(catalog.database)"
            case let .schema(s): return "schema \(s)"
            case let .tablesInSchema(s): return "all tables in schema \(s)"
            }
        }
        func checks(for role: String, _ privs: [RolePrivilege], _ object: RoleObject, expectAllowed: Bool) -> [RoleCheck] {
            let r = quoteLiteral(role)
            return privs.map { p in
                let sql: String, label: String
                switch object {
                case .database:
                    sql = "SELECT (CASE WHEN has_database_privilege(\(r), current_database(), '\(p.rawValue)') THEN 1 ELSE 0 END)::int AS allowed, 1::int AS total"
                    label = "\(role) can \(p.rawValue) on \(describe(object))"
                case let .schema(s):
                    sql = "SELECT (CASE WHEN has_schema_privilege(\(r), \(quoteLiteral(s)), '\(p.rawValue)') THEN 1 ELSE 0 END)::int AS allowed, 1::int AS total"
                    label = "\(role) can \(p.rawValue) on \(describe(object))"
                case let .tablesInSchema(s):
                    sql = """
                    SELECT (count(*) FILTER (WHERE has_table_privilege(\(r), c.oid, '\(p.rawValue)')))::int AS allowed, count(*)::int AS total
                      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                     WHERE n.nspname = \(quoteLiteral(s)) AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
                    """
                    label = "\(role) can \(p.rawValue) on \(describe(object))"
                }
                var tablesOnly = false
                if case .tablesInSchema = object { tablesOnly = true }
                return RoleCheck(label: label, sql: sql, expectAllowed: expectAllowed, allowEmpty: tablesOnly)
            }
        }
        func membershipCheck(_ member: String, _ role: String, expectAllowed: Bool) -> RoleCheck {
            RoleCheck(label: "\(member) is a member of \(role)",
                      sql: "SELECT (CASE WHEN pg_has_role(\(quoteLiteral(member)), \(quoteLiteral(role)), 'MEMBER') THEN 1 ELSE 0 END)::int AS allowed, 1::int AS total",
                      expectAllowed: expectAllowed)
        }
        func loginCheck(_ role: String, expectAllowed: Bool) -> RoleCheck {
            RoleCheck(label: "\(role) can log in",
                      sql: "SELECT (CASE WHEN rolcanlogin THEN 1 ELSE 0 END)::int AS allowed, 1::int AS total FROM pg_roles WHERE rolname = \(quoteLiteral(role))",
                      expectAllowed: expectAllowed)
        }
        func defaultProblem(_ privs: [RolePrivilege], _ schema: String, _ owner: String) -> String? {
            if privs.isEmpty { return "Pick at least one privilege." }
            if let bad = privs.first(where: { !RoleObject.tablesInSchema("").allowed.contains($0) }) { return "\(bad.rawValue) does not apply to tables." }
            if !catalog.schemas.contains(schema) { return "There is no schema named \"\(schema)\"." }
            if owner != catalog.me {
                guard let o = find(owner) else { return "There is no user named \"\(owner)\"." }
                if o.isSystem || o.superuser || o.createRole { return "\"\(owner)\" is not a user this app sets defaults for." }
            }
            return nil
        }
        func defaultCheck(_ role: String, _ p: RolePrivilege, _ schema: String, _ owner: String, expectAllowed: Bool) -> RoleCheck {
            RoleCheck(label: "\(role) gets \(p.rawValue) on new tables of \(owner) in \(schema)", sql: """
            SELECT LEAST(1, count(*))::int AS allowed, 1::int AS total FROM pg_default_acl d CROSS JOIN LATERAL aclexplode(d.defaclacl) a
             WHERE d.defaclrole = (SELECT oid FROM pg_roles WHERE rolname = \(quoteLiteral(owner))) AND d.defaclnamespace = (SELECT oid FROM pg_namespace WHERE nspname = \(quoteLiteral(schema)))
               AND d.defaclobjtype = 'r' AND a.grantee = (SELECT oid FROM pg_roles WHERE rolname = \(quoteLiteral(role))) AND a.privilege_type = '\(p.rawValue)'
            """, expectAllowed: expectAllowed)
        }
        func st(_ s: String) -> RoleStatement { RoleStatement(display: s, sql: s) }
        func list(_ privs: [RolePrivilege]) -> String {
            RolePrivilege.allCases.filter(privs.contains).map(\.rawValue).joined(separator: ", ")      // always the same order
        }

        switch change {
        case let .createUser(name, login, limit, until, memberOf):
            if let p = nameProblem(name) { return refuse(p) }
            if find(name) != nil || catalog.roles.contains(where: { $0.name.lowercased() == name.lowercased() }) {
                return refuse("A user or role named \"\(name)\" already exists.")
            }
            if let l = limit, !(1 ... 10_000).contains(l) { return refuse("The connection limit must be between 1 and 10,000, or empty for no limit.") }
            if let u = until, u <= now { return refuse("The expiry date must be in the future.") }
            var attrs = [login ? "LOGIN" : "NOLOGIN", "NOSUPERUSER", "NOCREATEDB", "NOCREATEROLE", "NOREPLICATION", "NOBYPASSRLS"]
            var attrsDisplay = attrs
            if login {
                guard let password else { return refuse("A user who can log in needs a password.") }
                if let p = passwordProblem(password) { return refuse(p) }
                guard let verifier = scramVerifier(password: password) else { return refuse("The phone could not prepare the password.") }
                attrs.append("PASSWORD \(quoteLiteral(verifier))")
                attrsDisplay.append("PASSWORD '********'")
            }
            if let l = limit { attrs.append("CONNECTION LIMIT \(l)"); attrsDisplay.append("CONNECTION LIMIT \(l)") }
            if let u = until {
                let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
                let t = "VALID UNTIL \(quoteLiteral(f.string(from: u)))"
                attrs.append(t); attrsDisplay.append(t)
            }
            var statements = [RoleStatement(display: "CREATE ROLE \(quoteIdent(name)) " + attrsDisplay.joined(separator: " "),
                                            sql: "CREATE ROLE \(quoteIdent(name)) " + attrs.joined(separator: " "))]
            var checkList = [loginCheck(name, expectAllowed: login)]
            var warnings: [String] = []
            for m in memberOf.sorted() {
                if let p = grantable(m) { return refuse(p) }
                statements.append(st("GRANT \(quoteIdent(m)) TO \(quoteIdent(name))"))
                checkList.append(membershipCheck(name, m, expectAllowed: true))
                if m.lowercased() == "pg_write_all_data" { warnings.append("pg_write_all_data lets this user change every table in the database.") }
            }
            if login { warnings.append("The password is prepared on the phone and sent as a SCRAM-SHA-256 verifier: the server never sees it. It is shown once; this app does not keep it.") }
            return .success(RolePlan(title: "Create \(login ? "user" : "role") \(name)", confirmWord: name, statements: statements, checks: checkList, warnings: warnings))

        case let .setPassword(role):
            if let p = target(role) { return refuse(p) }
            guard let password else { return refuse("Enter the new password.") }
            if let p = passwordProblem(password) { return refuse(p) }
            guard let verifier = scramVerifier(password: password) else { return refuse("The phone could not prepare the password.") }
            return .success(RolePlan(title: "New password for \(role)", confirmWord: role,
                                     statements: [RoleStatement(display: "ALTER ROLE \(quoteIdent(role)) PASSWORD '********'", sql: "ALTER ROLE \(quoteIdent(role)) PASSWORD \(quoteLiteral(verifier))")],
                                     checks: [],
                                     warnings: ["Anything that logs in as \(role) with the old password stops working. Sessions that are already open are not ended."]))

        case let .setLogin(role, allowed):
            if let p = target(role) { return refuse(p) }
            return .success(RolePlan(title: allowed ? "Let \(role) log in" : "Stop \(role) from logging in", confirmWord: role,
                                     statements: [st("ALTER ROLE \(quoteIdent(role)) \(allowed ? "LOGIN" : "NOLOGIN")")],
                                     checks: [loginCheck(role, expectAllowed: allowed)],
                                     warnings: allowed ? [] : ["Sessions that are already open stay open until they end; end them from the Sessions screen."]))

        case let .grant(privs, object, to):
            if let p = target(to) { return refuse(p) }
            if let p = objectProblem(object) ?? privilegeProblem(privs, object) { return refuse(p) }
            var warnings: [String] = []
            if privs.contains(.create) { warnings.append("CREATE lets \(to) create objects in \(describe(object)).") }
            if case .tablesInSchema = object, privs.contains(.insert) || privs.contains(.update) || privs.contains(.delete) {
                warnings.append("This lets \(to) change data in every existing table of the schema. Tables made later are not covered.")
            } else if case .tablesInSchema = object { warnings.append("Only the tables that exist now are covered, not tables made later.") }
            return .success(RolePlan(title: "Grant \(list(privs)) to \(to)", confirmWord: to,
                                     statements: [st("GRANT \(list(privs)) \(clause(object)) TO \(quoteIdent(to))")],
                                     checks: checks(for: to, privs, object, expectAllowed: true), warnings: warnings))

        case let .revoke(privs, object, from):
            if let p = target(from) { return refuse(p) }
            if let p = objectProblem(object) ?? privilegeProblem(privs, object) { return refuse(p) }
            return .success(RolePlan(title: "Revoke \(list(privs)) from \(from)", confirmWord: from,
                                     statements: [st("REVOKE \(list(privs)) \(clause(object)) FROM \(quoteIdent(from))")],
                                     checks: checks(for: from, privs, object, expectAllowed: false),
                                     warnings: ["This removes what was granted to \(from) directly. Access that comes from PUBLIC or from a role \(from) belongs to stays; the result says so."]))

        case let .grantRole(role, to):
            if let p = target(to) { return refuse(p) }
            if let p = grantable(role) { return refuse(p) }
            if role == to { return refuse("A role cannot be a member of itself.") }
            if let r = find(role), r.memberOf.contains(to) { return refuse("\"\(role)\" is already a member of \"\(to)\": that would be a loop.") }
            var warnings = ["\(to) gets everything \(role) may do."]
            if role.lowercased() == "pg_write_all_data" { warnings.append("pg_write_all_data lets \(to) change every table in the database.") }
            return .success(RolePlan(title: "Make \(to) a member of \(role)", confirmWord: to,
                                     statements: [st("GRANT \(quoteIdent(role)) TO \(quoteIdent(to))")],
                                     checks: [membershipCheck(to, role, expectAllowed: true)], warnings: warnings))

        case let .revokeRole(role, from):
            if let p = target(from) { return refuse(p) }
            if find(role) == nil { return refuse("There is no role named \"\(role)\".") }
            return .success(RolePlan(title: "Remove \(from) from \(role)", confirmWord: from,
                                     statements: [st("REVOKE \(quoteIdent(role)) FROM \(quoteIdent(from))")],
                                     checks: [membershipCheck(from, role, expectAllowed: false)],
                                     warnings: ["Membership that comes through another role stays; the result says so."]))

        case let .defaultGrant(privs, schema, owner, to):
            if let p = target(to) { return refuse(p) }
            if let p = defaultProblem(privs, schema, owner) { return refuse(p) }
            return .success(RolePlan(title: "Default \(list(privs)) on new tables for \(to)", confirmWord: to,
                                     statements: [st("ALTER DEFAULT PRIVILEGES FOR ROLE \(quoteIdent(owner)) IN SCHEMA \(quoteIdent(schema)) GRANT \(list(privs)) ON TABLES TO \(quoteIdent(to))")],
                                     checks: privs.map { defaultCheck(to, $0, schema, owner, expectAllowed: true) },
                                     warnings: ["Applies to tables that \(owner) creates in schema \(schema) from now on. Tables that exist now are not changed: use \"Grant privileges\" for those.",
                                                "Tables created by any other user are not covered."]))

        case let .defaultRevoke(privs, schema, owner, from):
            if let p = target(from) { return refuse(p) }
            if let p = defaultProblem(privs, schema, owner) { return refuse(p) }
            return .success(RolePlan(title: "Stop default \(list(privs)) on new tables for \(from)", confirmWord: from,
                                     statements: [st("ALTER DEFAULT PRIVILEGES FOR ROLE \(quoteIdent(owner)) IN SCHEMA \(quoteIdent(schema)) REVOKE \(list(privs)) ON TABLES FROM \(quoteIdent(from))")],
                                     checks: privs.map { defaultCheck(from, $0, schema, owner, expectAllowed: false) },
                                     warnings: ["Only the default for tables \(owner) creates in schema \(schema) from now on. What \(from) may already do on existing tables stays."]))

        case let .dropUser(role):
            if let p = target(role) { return refuse(p) }
            guard let d = dependencies, d.role == role else { return refuse("What \"\(role)\" owns could not be checked, so it is not dropped.") }
            if d.sessions > 0 { return refuse("\"\(role)\" has \(d.sessions) open session\(d.sessions == 1 ? "" : "s"). End them from the Sessions screen first.") }
            if d.owned > 0 {
                return refuse("\"\(role)\" owns \(d.owned) object\(d.owned == 1 ? "" : "s") here" + (d.ownedSamples.isEmpty ? "" : " (\(d.ownedSamples.joined(separator: ", "))\(d.owned > d.ownedSamples.count ? ", …" : ""))")
                              + ". Dropping the user would have to throw them away or hand them over: do that yourself first (REASSIGN OWNED), the phone never does.")
            }
            if d.privileges > 0 { return refuse("\"\(role)\" still has privileges on \(d.privileges) object\(d.privileges == 1 ? "" : "s") here. Revoke them first (Revoke privileges).") }
            var warnings: [String] = []
            if !d.privilegesChecked { warnings.append("The privileges this user holds could not be checked (that needs a superuser). PostgreSQL itself refuses the drop if it still holds any, and then nothing changes.") }
            warnings += ["This cannot be undone. The user and its password are gone; recreating it makes a new user.",
                            "PostgreSQL checks the other databases of this server too: if \"\(role)\" owns or holds anything there, it refuses and nothing changes."]
            if let r = find(role), !r.members.isEmpty { warnings.append("\(r.members.joined(separator: ", ")) belong to \"\(role)\" and lose that membership.") }
            return .success(RolePlan(title: "Drop user \(role)", confirmWord: "drop \(role)",
                                     statements: [st("DROP ROLE \(quoteIdent(role))")],
                                     checks: [RoleCheck(label: "\(role) exists", sql: "SELECT count(*)::int AS allowed, 1::int AS total FROM pg_roles WHERE rolname = \(quoteLiteral(role))", expectAllowed: false)],
                                     warnings: warnings))
        }
    }

    /// A short sentence for a check result, for the screen.
    static func describe(_ r: RoleCheckResult) -> String {
        if r.total == 0, r.allowEmpty { return "\(r.label): the schema has no tables yet, so there is nothing to cover" }
        if r.total > 1 {
            return r.expectAllowed ? "\(r.label): \(r.allowed) of \(r.total) tables" : (r.allowed == 0 ? "\(r.label): no table" : "\(r.label): still \(r.allowed) of \(r.total) tables")
        }
        return r.expectAllowed ? (r.met ? r.label : "NOT true: \(r.label)") : (r.met ? "\(r.label): no" : "Still true (through PUBLIC or another role): \(r.label)")
    }
}

// MARK: - Queries

extension PostgresDirect {
    static let rolesSQL = """
    SELECT r.rolname::text AS name, r.rolcanlogin AS login, r.rolsuper AS super, r.rolcreaterole AS createrole, r.rolcreatedb AS createdb,
           r.rolreplication AS repl, r.rolbypassrls AS bypassrls, r.rolinherit AS inherit, r.rolconnlimit::int AS connlimit, r.rolvaliduntil AS valid_until,
           ARRAY(SELECT b.rolname::text FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.roleid WHERE m.member = r.oid ORDER BY 1) AS member_of,
           ARRAY(SELECT b.rolname::text FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.member WHERE m.roleid = r.oid ORDER BY 1) AS members
      FROM pg_roles r ORDER BY r.rolname
    """

    static let userSchemasSQL = "SELECT nspname::text AS name FROM pg_namespace WHERE nspname NOT LIKE 'pg\\_%' AND nspname <> 'information_schema' ORDER BY 1 LIMIT 100"

    static func roleCatalog(on conn: PostgresConnection) async throws -> PGRoleCatalog {
        let who = try await rows(conn, "SELECT current_user::text AS me, current_database()::text AS db").first!
        let roles = try await rows(conn, rolesSQL).map { r in
            PGRole(name: try r["name"].decode(String.self), canLogin: try r["login"].decode(Bool.self), superuser: try r["super"].decode(Bool.self),
                   createRole: try r["createrole"].decode(Bool.self), createDb: try r["createdb"].decode(Bool.self),
                   replication: try r["repl"].decode(Bool.self), bypassRLS: (try? r["bypassrls"].decode(Bool.self)) ?? false,
                   inherits: try r["inherit"].decode(Bool.self), connectionLimit: try r["connlimit"].decode(Int.self),
                   validUntil: (try? r["valid_until"].decode(Date?.self)) ?? nil,
                   memberOf: (try? r["member_of"].decode([String].self)) ?? [], members: (try? r["members"].decode([String].self)) ?? [])
        }
        let schemas = try await rows(conn, userSchemasSQL).compactMap { try? $0["name"].decode(String.self) }
        return PGRoleCatalog(me: try who["me"].decode(String.self), database: try who["db"].decode(String.self), roles: roles, schemas: schemas)
    }

    static func roleCatalog(_ db: DirectDatabase, password: String) async throws -> PGRoleCatalog {
        try await withConnection(db, password: password) { try await roleCatalog(on: $0) }
    }

    /// What `role` owns or holds in this database. `pg_shdepend` is the exact answer (readable by everyone on a stock server): where it is not readable, the objects that
    /// can be seen in the catalogs are counted (relations, functions, schemas, types) and PostgreSQL's own DROP ROLE is the final check.
    static func roleDependencies(_ db: DirectDatabase, password: String, role name: String) async throws -> PGRoleDependencies {
        try await withConnection(db, password: password) { conn in
            let r = RoleAdmin.quoteLiteral(name)
            guard try await rows(conn, "SELECT 1 FROM pg_roles WHERE rolname = \(r)").first != nil else { throw BackendError.invalid("There is no user named \"\(name)\".") }
            // a check that cannot run is never read as "nothing found": the drop is then refused, not allowed
            guard let sessionRow = try? await rows(conn, "SELECT count(*)::int AS n FROM pg_stat_activity WHERE usename = \(r)").first, let sessions = try? sessionRow["n"].decode(Int.self) else {
                throw BackendError.invalid("The open sessions of \"\(name)\" could not be checked, so it is not dropped.")
            }
            var owned = 0, privileges = 0, privilegesChecked = true
            var samples: [String] = []
            if let row = try? await rows(conn, """
               SELECT (count(*) FILTER (WHERE deptype = 'o'))::int AS o, (count(*) FILTER (WHERE deptype = 'a'))::int AS a
                 FROM pg_shdepend WHERE refclassid = 'pg_authid'::regclass AND refobjid = (SELECT oid FROM pg_roles WHERE rolname = \(r))
                  AND dbid IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))
               """).first {
                owned = (try? row["o"].decode(Int.self)) ?? 0; privileges = (try? row["a"].decode(Int.self)) ?? 0
            } else if let row = try? await rows(conn, """
               SELECT (SELECT count(*) FROM pg_class WHERE relowner = o.oid) + (SELECT count(*) FROM pg_proc WHERE proowner = o.oid)
                    + (SELECT count(*) FROM pg_namespace WHERE nspowner = o.oid) + (SELECT count(*) FROM pg_database WHERE datdba = o.oid)
                    + (SELECT count(*) FROM pg_type WHERE typowner = o.oid AND typrelid = 0 AND typelem = 0) AS n
                 FROM pg_roles o WHERE o.rolname = \(r)
               """).first, let n = try? row["n"].decode(Int64.self) {
                owned = Int(n); privilegesChecked = false          // without pg_shdepend the privileges the user holds on other objects cannot be counted
            } else {
                throw BackendError.invalid("What \"\(name)\" owns could not be checked, so it is not dropped.")
            }
            if owned > 0, let rows = try? await rows(conn, """
               SELECT n.nspname || '.' || c.relname AS o FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE c.relowner = (SELECT oid FROM pg_roles WHERE rolname = \(r)) AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f') ORDER BY 1 LIMIT 3
               """) {
                samples = rows.compactMap { try? $0["o"].decode(String.self) }
            }
            return PGRoleDependencies(role: name, owned: owned, ownedSamples: samples, privileges: privileges, sessions: sessions, privilegesChecked: privilegesChecked)
        }
    }

    /// What `name` may do in this database right now (effective: through PUBLIC and through the roles it belongs to).
    static func roleAccess(_ db: DirectDatabase, password: String, role name: String) async throws -> PGRoleAccess {
        try await withConnection(db, password: password) { conn in
            let catalog = try await roleCatalog(on: conn)
            guard let role = catalog.roles.first(where: { $0.name == name }) else { throw BackendError.invalid("There is no user named \"\(name)\".") }
            let r = RoleAdmin.quoteLiteral(name)
            let d = try await rows(conn, """
            SELECT has_database_privilege(\(r), current_database(), 'CONNECT') AS c, has_database_privilege(\(r), current_database(), 'CREATE') AS cr,
                   has_database_privilege(\(r), current_database(), 'TEMPORARY') AS t
            """).first!
            let usage = try await rows(conn, """
            SELECT n.nspname::text AS name, has_schema_privilege(\(r), n.oid, 'USAGE') AS u, has_schema_privilege(\(r), n.oid, 'CREATE') AS c
              FROM pg_namespace n WHERE n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema' ORDER BY 1 LIMIT 100
            """)
            let tables = try await rows(conn, """
            SELECT n.nspname::text AS name, count(*)::int AS total,
                   (count(*) FILTER (WHERE has_table_privilege(\(r), c.oid, 'SELECT')))::int AS sel,
                   (count(*) FILTER (WHERE has_table_privilege(\(r), c.oid, 'INSERT')))::int AS ins,
                   (count(*) FILTER (WHERE has_table_privilege(\(r), c.oid, 'UPDATE')))::int AS upd,
                   (count(*) FILTER (WHERE has_table_privilege(\(r), c.oid, 'DELETE')))::int AS del
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'
             GROUP BY 1
            """)
            var byName: [String: PostgresRandomAccessRow] = [:]
            for t in tables { if let n = try? t["name"].decode(String.self) { byName[n] = t } }
            let schemas = usage.compactMap { row -> PGSchemaAccess? in
                guard let n = try? row["name"].decode(String.self) else { return nil }
                let t = byName[n]
                func i(_ k: String) -> Int { (try? t?[k].decode(Int.self)) ?? 0 }
                return PGSchemaAccess(schema: n, usage: (try? row["u"].decode(Bool.self)) ?? false, create: (try? row["c"].decode(Bool.self)) ?? false,
                                      tables: i("total"), canSelect: i("sel"), canInsert: i("ins"), canUpdate: i("upd"), canDelete: i("del"))
            }
            return PGRoleAccess(role: role, connect: try d["c"].decode(Bool.self), createInDatabase: try d["cr"].decode(Bool.self),
                                temporary: try d["t"].decode(Bool.self), schemas: schemas)
        }
    }

    /// Runs the statements in ONE transaction, reads the checks back inside it, then commits (or rolls back for a dry run, or on any error).
    static func applyRoleChange(_ db: DirectDatabase, password: String, statements: [RoleStatement], checks: [RoleCheck], dryRun: Bool) async throws -> RoleOutcome {
        try await withConnection(db, password: password) { conn in
            _ = try await rows(conn, "SET lock_timeout = '5s'")
            _ = try await rows(conn, "BEGIN")
            do {
                for s in statements {
                    do { _ = try await rows(conn, s.sql) }
                    catch { throw BackendError.invalid("\(DirectErrors.describe(error))\n\nFailed: \(s.display)\nNothing was changed.") }
                }
                var results: [RoleCheckResult] = []
                for c in checks {
                    let row = try await rows(conn, c.sql).first
                    results.append(RoleCheckResult(label: c.label, allowed: (try? row?["allowed"].decode(Int.self)) ?? 0,
                                                   total: (try? row?["total"].decode(Int.self)) ?? 0, expectAllowed: c.expectAllowed, allowEmpty: c.allowEmpty))
                }
                _ = try await rows(conn, dryRun ? "ROLLBACK" : "COMMIT")
                return RoleOutcome(dryRun: dryRun, checks: results)
            } catch {
                _ = try? await rows(conn, "ROLLBACK")
                throw error
            }
        }
    }
}
