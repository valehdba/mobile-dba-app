import Foundation
import PostgresNIO

// F43: the extensions of a PostgreSQL database: installed against available, and which are behind. PostgreSQL only. Read-only: the statement to update one
// is shown for copying, never run (an extension update runs its own script as a superuser and can change objects other things depend on).

struct PGExtension: Identifiable, Equatable, Sendable {
    let name: String
    let installedVersion: String
    let defaultVersion: String?         // the newest version the server has files for; nil when the files are gone
    let schema: String
    let comment: String?
    let relocatable: Bool
    var id: String { name }

    /// The files of a newer version are on the server and this database has not been updated to it.
    var updateAvailable: Bool { defaultVersion.map { PGExtensionVersion.isOlder(installedVersion, than: $0) } ?? false }
    /// The extension is installed but the server no longer has its files (a library that was removed or a server rebuilt without it).
    var filesMissing: Bool { defaultVersion == nil && name != "plpgsql" }
    var updateStatement: String { "ALTER EXTENSION \(RoleAdmin.quoteIdent(name)) UPDATE;" }
}

struct PGAvailableExtension: Identifiable, Equatable, Sendable {
    let name: String
    let defaultVersion: String
    let comment: String?
    var id: String { name }
}

struct ExtensionReport: Equatable, Sendable {
    let installed: [PGExtension]
    let available: [PGAvailableExtension]       // on the server and not installed in this database
    let serverVersion: String
}

struct ExtensionFinding: Identifiable, Equatable {
    let severity: Severity
    let text: String
    var id: String { text }
}

enum Extensions {
    /// Extensions a DBA usually wants: shown as a hint when they are available and not installed.
    static let usual: [(name: String, why: String)] = [
        ("pg_stat_statements", "the statements that cost the most (Tools > Top SQL needs it)"),
        ("pg_buffercache", "what is in shared_buffers"),
        ("pgstattuple", "exact table and index bloat"),
        ("pg_trgm", "fast LIKE and similarity search"),
    ]

    static func findings(_ r: ExtensionReport) -> [ExtensionFinding] {
        var out: [ExtensionFinding] = []
        for e in r.installed {
            if e.updateAvailable {
                out.append(ExtensionFinding(severity: e.name == "pg_stat_statements" ? .warning : .ok,
                                            text: "\(e.name) is at \(e.installedVersion); \(e.defaultVersion ?? "?") is on the server. After a server upgrade an extension stays at its old version until it is updated: \(e.updateStatement)"))
            }
            if e.filesMissing {
                out.append(ExtensionFinding(severity: .warning, text: "\(e.name) is installed (\(e.installedVersion)) but the server has no files for it: it cannot be updated or recreated, and may stop working."))
            }
        }
        for (name, why) in usual where r.available.contains(where: { $0.name == name }) && !r.installed.contains(where: { $0.name == name }) {
            out.append(ExtensionFinding(severity: .ok, text: "\(name) is available but not installed here: \(why). CREATE EXTENSION \(name);"))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static let installedExtensionsSQL = """
    SELECT e.extname::text AS name, e.extversion::text AS installed, a.default_version::text AS dflt, n.nspname::text AS schema, a.comment::text AS comment, e.extrelocatable AS reloc
      FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace LEFT JOIN pg_available_extensions a ON a.name = e.extname ORDER BY e.extname
    """
    static let availableExtensionsSQL = """
    SELECT a.name::text AS name, a.default_version::text AS dflt, a.comment::text AS comment FROM pg_available_extensions a
     WHERE a.installed_version IS NULL ORDER BY a.name
    """

    static func extensionReport(_ db: DirectDatabase, password: String) async throws -> ExtensionReport {
        try await withConnection(db, password: password) { conn in
            let installed: [PGExtension] = try await rows(conn, installedExtensionsSQL).compactMap { r in
                guard let n = try? r["name"].decode(String.self), let v = try? r["installed"].decode(String.self) else { return nil }
                return PGExtension(name: n, installedVersion: v, defaultVersion: (try? r["dflt"].decode(String?.self)) ?? nil, schema: (try? r["schema"].decode(String.self)) ?? "?",
                                   comment: (try? r["comment"].decode(String?.self)) ?? nil, relocatable: (try? r["reloc"].decode(Bool.self)) ?? false)
            }
            let available: [PGAvailableExtension] = ((try? await rows(conn, availableExtensionsSQL)) ?? []).compactMap { r in
                guard let n = try? r["name"].decode(String.self) else { return nil }
                return PGAvailableExtension(name: n, defaultVersion: (try? r["dflt"].decode(String.self)) ?? "", comment: (try? r["comment"].decode(String?.self)) ?? nil)
            }
            let v = try await rows(conn, "SELECT current_setting('server_version') AS v").first!["v"].decode(String.self)
            return ExtensionReport(installed: installed, available: available, serverVersion: v)
        }
    }
}
