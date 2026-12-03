import Foundation
import PostgresNIO

// F53: a read-only security check of a PostgreSQL server and database: who can log in with what, how passwords are stored, what PUBLIC may do, functions
// that run with their owner's rights, languages that can run code on the server. Every check stands alone and says "not checked" when this user may not read
// what it needs (the password column of pg_authid is for superusers only): never "fine" by default. It looks at the catalogs and settings; the access rules
// (pg_hba.conf) have their own screen.

enum SecurityLevel: Int, Comparable, Sendable {
    case notChecked = 0, ok, info, warning, critical
    static func < (a: SecurityLevel, b: SecurityLevel) -> Bool { a.rawValue < b.rawValue }
}

struct SecurityItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let level: SecurityLevel
    let detail: String
    let names: [String]
}

struct PGSecurityRole: Equatable, Sendable {
    let name: String
    let superuser: Bool, login: Bool, createRole: Bool, createDb: Bool, replication: Bool, bypassRLS: Bool
    let validUntil: Date?
}

/// What was read. `nil` means "could not be read".
struct SecurityFacts: Equatable, Sendable {
    var me = ""
    var roles: [PGSecurityRole]?
    var noPassword: [String]?                // login roles with no password (superusers only can see)
    var md5Passwords: [String]?
    var passwordEncryption: String?
    var ssl: String?
    var publicCanCreateInPublicSchema: Bool?
    var definerWithoutSearchPath: [String]?
    var untrustedLanguages: [String]?
    var dangerousMembers: [String]?          // "alice (pg_write_server_files)"
    var now = Date()
}

enum SecurityRules {
    static func items(_ f: SecurityFacts) -> [SecurityItem] {
        var out: [SecurityItem] = []
        func add(_ id: String, _ title: String, _ level: SecurityLevel, _ detail: String, _ names: [String] = []) { out.append(SecurityItem(id: id, title: title, level: level, detail: detail, names: names)) }

        if let roles = f.roles {
            let supers = roles.filter { $0.superuser && $0.login }.map(\.name).sorted()
            let others = supers.filter { $0 != f.me }
            add("superusers", "Superusers that can log in", supers.count > 2 ? .warning : (others.isEmpty ? .ok : .info),
                supers.count > 2 ? "\(supers.count) login superusers. Each one can read and change everything, and run programs on the server. Keep this to the few people who need it."
                                 : (others.isEmpty ? "Only the user this phone connects as." : "Besides the user this phone connects as."), supers)
            let privileged = roles.filter { !$0.superuser && $0.login && ($0.createRole || $0.replication || $0.bypassRLS) }
            add("privileged", "Login roles with special powers", privileged.isEmpty ? .ok : .info,
                privileged.isEmpty ? "None." : "CREATEROLE can make users and hand out roles, REPLICATION can read every change, BYPASSRLS ignores row-level security.",
                privileged.map { r in r.name + " (" + [r.createRole ? "createrole" : nil, r.replication ? "replication" : nil, r.bypassRLS ? "bypassrls" : nil].compactMap { $0 }.joined(separator: ", ") + ")" }.sorted())
            let expired = roles.filter { $0.login && ($0.validUntil.map { $0 < f.now } ?? false) }.map(\.name).sorted()
            add("expired", "Expired passwords", expired.isEmpty ? .ok : .info, expired.isEmpty ? "No login role has an expired password." : "These users cannot log in with a password until it is renewed (or the role is no longer needed and can be removed).", expired)
        } else { add("superusers", "Roles", .notChecked, "The roles could not be read.") }

        if let np = f.noPassword {
            let privileged = Set((f.roles ?? []).filter { $0.superuser || $0.createRole }.map(\.name))
            let bad = np.filter { privileged.contains($0) }.sorted()
            add("nopassword", "Login without a password", bad.isEmpty ? (np.isEmpty ? .ok : .info) : .warning,
                bad.isEmpty ? (np.isEmpty ? "Every login role has a password." : "Some login roles have no password (fine when they use a certificate, peer or LDAP login).") : "A superuser or user manager with no password. That is only safe when the access rules use a certificate or peer login for it.",
                bad.isEmpty ? np.sorted() : bad)
        } else { add("nopassword", "Login without a password", .notChecked, "Reading the stored passwords needs a superuser.") }

        if let md5 = f.md5Passwords {
            add("md5", "Passwords stored as MD5", md5.isEmpty ? .ok : .warning,
                md5.isEmpty ? "No password is stored as MD5." : "MD5 password hashes are weak: anyone who copies the hash can log in with it. Set the passwords again with password_encryption = scram-sha-256.", md5.sorted())
        } else { add("md5", "Passwords stored as MD5", .notChecked, "Reading the stored passwords needs a superuser.") }

        if let pe = f.passwordEncryption { add("pwenc", "New passwords are stored as", pe == "scram-sha-256" ? .ok : .warning, pe == "scram-sha-256" ? "scram-sha-256." : "\(pe): new passwords are weak. Set password_encryption = scram-sha-256.") }
        if let ssl = f.ssl { add("ssl", "Encrypted connections", ssl == "on" ? .ok : .warning, ssl == "on" ? "SSL is on." : "SSL is off: passwords and data cross the network in clear text unless a tunnel is used.") }
        if let p = f.publicCanCreateInPublicSchema {
            add("publiccreate", "Everyone may create in schema public", p ? .warning : .ok, p ? "Every user can create objects in schema public (the default before PostgreSQL 15), which allows planting objects other users run by accident. REVOKE CREATE ON SCHEMA public FROM PUBLIC." : "Only the owner can.")
        }
        if let d = f.definerWithoutSearchPath {
            add("definer", "SECURITY DEFINER functions without a fixed search_path", d.isEmpty ? .ok : .warning,
                d.isEmpty ? "None." : "These run with their owner's rights and use the caller's search_path: a caller can put their own objects first and run code as the owner. Add SET search_path to each.", d)
        }
        if let l = f.untrustedLanguages {
            add("languages", "Languages that can run code on the server", l.isEmpty ? .ok : .warning,
                l.isEmpty ? "No untrusted procedural language is installed." : "Anyone who can create functions in these languages can run code as the server's operating system user.", l.sorted())
        }
        if let m = f.dangerousMembers {
            add("dangerous", "Roles that reach the server's files or programs", m.isEmpty ? .ok : .warning,
                m.isEmpty ? "No ordinary user belongs to pg_execute_server_program, pg_read_server_files or pg_write_server_files." : "These roles give access to files and programs on the database machine.", m.sorted())
        }
        return out
    }

    /// Only what needs attention, worst first (the status text).
    static func findings(_ items: [SecurityItem]) -> [HealthIssue] {
        items.filter { $0.level >= .warning }.sorted { $0.level > $1.level }.map {
            HealthIssue(severity: $0.level == .critical ? .critical : .warning, text: "\($0.title): " + ($0.names.isEmpty ? $0.detail : "\($0.names.prefix(5).joined(separator: ", "))\($0.names.count > 5 ? ", …" : ""). \($0.detail)"))
        }
    }
}

extension PostgresDirect {
    static func securityFacts(_ db: DirectDatabase, password: String) async throws -> SecurityFacts {
        try await withConnection(db, password: password) { conn in
            var f = SecurityFacts()
            f.me = (try? await rows(conn, "SELECT current_user::text AS u").first?["u"].decode(String.self)) ?? ""
            f.roles = (try? await rows(conn, "SELECT rolname::text AS n, rolsuper, rolcanlogin, rolcreaterole, rolcreatedb, rolreplication, rolbypassrls, rolvaliduntil FROM pg_roles WHERE rolname !~ '^pg_' ORDER BY 1"))?.compactMap { r in
                guard let n = try? r["n"].decode(String.self) else { return nil }
                func b(_ k: String) -> Bool { (try? r[k].decode(Bool.self)) ?? false }
                return PGSecurityRole(name: n, superuser: b("rolsuper"), login: b("rolcanlogin"), createRole: b("rolcreaterole"), createDb: b("rolcreatedb"), replication: b("rolreplication"),
                                      bypassRLS: b("rolbypassrls"), validUntil: (try? r["rolvaliduntil"].decode(Date?.self)) ?? nil)
            }
            if let rs = try? await rows(conn, "SELECT rolname::text AS n, rolpassword IS NULL AS nopw, coalesce(rolpassword LIKE 'md5%', false) AS md5 FROM pg_authid WHERE rolcanlogin AND rolname !~ '^pg_'") {
                f.noPassword = rs.compactMap { r in ((try? r["nopw"].decode(Bool.self)) ?? false) ? try? r["n"].decode(String.self) : nil }
                f.md5Passwords = rs.compactMap { r in ((try? r["md5"].decode(Bool.self)) ?? false) ? try? r["n"].decode(String.self) : nil }
            }
            for r in (try? await rows(conn, "SELECT name::text AS n, setting::text AS v FROM pg_settings WHERE name IN ('password_encryption', 'ssl')")) ?? [] {
                let n = try? r["n"].decode(String.self), v = try? r["v"].decode(String.self)
                if n == "password_encryption" { f.passwordEncryption = v } else if n == "ssl" { f.ssl = v }
            }
            f.publicCanCreateInPublicSchema = (try? await rows(conn, "SELECT has_schema_privilege('public', 'public', 'CREATE') AS c").first?["c"].decode(Bool.self))
            f.definerWithoutSearchPath = (try? await rows(conn, """
            SELECT n.nspname || '.' || p.proname AS f FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE p.prosecdef AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_'
               AND (p.proconfig IS NULL OR NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%'))
               AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
             ORDER BY 1 LIMIT 30
            """))?.compactMap { try? $0["f"].decode(String.self) }
            f.untrustedLanguages = (try? await rows(conn, "SELECT lanname::text AS n FROM pg_language WHERE NOT lanpltrusted AND lanname NOT IN ('c', 'internal') ORDER BY 1"))?.compactMap { try? $0["n"].decode(String.self) }
            f.dangerousMembers = (try? await rows(conn, """
            SELECT m.rolname::text || ' (' || r.rolname::text || ')' AS x FROM pg_auth_members am JOIN pg_roles r ON r.oid = am.roleid JOIN pg_roles m ON m.oid = am.member
             WHERE r.rolname IN ('pg_execute_server_program', 'pg_read_server_files', 'pg_write_server_files') AND NOT m.rolsuper ORDER BY 1
            """))?.compactMap { try? $0["x"].decode(String.self) }
            return f
        }
    }
}
