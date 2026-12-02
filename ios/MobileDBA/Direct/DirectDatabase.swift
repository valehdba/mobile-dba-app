import Foundation
import OracleNIO

enum TLSMode: String, Codable, CaseIterable, Identifiable {
    case off, on, onUnverified
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .on: return "On (verify certificate)"
        case .onUnverified: return "On (don't verify)"
        }
    }
}

/// How to log in to Oracle. SYS (and any account with SYSDBA/SYSOPER) must connect with the matching privilege.
enum OracleRole: String, Codable, CaseIterable, Identifiable {
    case normal, sysdba, sysoper
    var id: String { rawValue }
    var label: String {
        switch self {
        case .normal: return "Normal"
        case .sysdba: return "SYSDBA"
        case .sysoper: return "SYSOPER"
        }
    }
    var mode: AuthenticationMode {
        switch self {
        case .normal: return .default
        case .sysdba: return .sysDBA
        case .sysoper: return .sysOPER
        }
    }
}

/// A database the user added in Settings, reached straight from the phone. The password is NOT part of this
/// struct: it lives in the iOS Keychain under `keychainAccount`.
struct DirectDatabase: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var kind: DBKind = .postgres
    var host = ""
    var port = 5432
    var database = ""            // PostgreSQL database name, or the Oracle service name (or SID)
    var oracleUsesSID = false
    var oracleRole: OracleRole = .normal   // Oracle only: connect as a normal user, or AS SYSDBA / AS SYSOPER
    var username = ""
    var tls: TLSMode = .off
    var allowKill = false
    var allowQuery = false            // F22: PostgreSQL only: Tools > Query (read-only statements)
    var allowAdmin = false            // F30: PostgreSQL only: Tools > Users (create users, grant and revoke)
    var allowMaintenance = false      // F36: PostgreSQL only: Tools > Maintenance (VACUUM, ANALYZE, REINDEX CONCURRENTLY)
    var allowStorageChanges = false   // Oracle only: resize a datafile / add a datafile from the Tablespaces screen
    var group = ""                   // optional: "Production", "Staging" ...; empty means no group
    var ssh = SSHSettings()          // optional SSH terminal on the server; the password is in the Keychain
    var limits = AlertLimits()       // F28: the limits behind the dot and the alerts (PostgreSQL)

    var keychainAccount: String { "dbpw.\(id.uuidString)" }
    var sshKeychainAccount: String { "sshpw.\(id.uuidString)" }
    var sshKeyKeychainAccount: String { "sshkey.\(id.uuidString)" }
    var targetId: String { "direct-\(id.uuidString)" }
    static let targetPrefix = "direct-"

    var defaultPort: Int { kind == .postgres ? 5432 : 1521 }
    var databaseLabel: String { kind == .postgres ? "Database name" : (oracleUsesSID ? "SID" : "Service name") }

    /// How the rest of the app sees it: just another target.
    var asTarget: Target {
        Target(id: targetId, name: name.isEmpty ? host : name, kind: kind, allowKill: allowKill, allowQuery: allowQuery && kind == .postgres, allowAdmin: allowAdmin && kind == .postgres, allowMaintenance: allowMaintenance && kind == .postgres)
    }

    var summary: String {
        "\(kind.label) · \(host):\(port)/\(database)" + (kind == .oracle && oracleRole != .normal ? " · as \(oracleRole.label)" : "")
    }

    /// Why this entry cannot be saved yet, or nil.
    func validationProblem(password: String, sshPassword: String = "", sshKey: String = "") -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the host or IP address." }
        if !(1 ... 65535).contains(port) { return "The port must be between 1 and 65535." }
        if database.trimmingCharacters(in: .whitespaces).isEmpty { return kind == .postgres ? "Enter the database name." : "Enter the service name." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the user name." }
        if password.isEmpty { return "Enter the password." }
        if let p = ssh.validationProblem(dbHost: host, password: sshPassword, key: sshKey) { return p }
        return nil
    }
}

enum BackendError: LocalizedError {
    case unsupported(String)
    case timeout(Double)
    case invalid(String)
    case privilege(String)   // connected, but a grant is missing; the message says which

    var errorDescription: String? {
        switch self {
        case let .unsupported(what): return what
        case let .timeout(s): return "The database did not answer within \(Int(s)) seconds."
        case let .invalid(what): return what
        case let .privilege(what): return what
        }
    }
}

/// Databases saved before the Oracle login role existed have no such key: they load as a normal login.
extension DirectDatabase {
    private enum CodingKeys: String, CodingKey { case id, name, kind, host, port, database, oracleUsesSID, oracleRole, username, tls, allowKill, allowQuery, allowAdmin, allowMaintenance, allowStorageChanges, group, ssh, limits }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(DBKind.self, forKey: .kind)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        database = try c.decode(String.self, forKey: .database)
        oracleUsesSID = try c.decodeIfPresent(Bool.self, forKey: .oracleUsesSID) ?? false
        oracleRole = try c.decodeIfPresent(OracleRole.self, forKey: .oracleRole) ?? .normal
        username = try c.decode(String.self, forKey: .username)
        tls = try c.decodeIfPresent(TLSMode.self, forKey: .tls) ?? .off
        allowKill = try c.decodeIfPresent(Bool.self, forKey: .allowKill) ?? false
        allowQuery = try c.decodeIfPresent(Bool.self, forKey: .allowQuery) ?? false
        allowAdmin = try c.decodeIfPresent(Bool.self, forKey: .allowAdmin) ?? false
        allowMaintenance = try c.decodeIfPresent(Bool.self, forKey: .allowMaintenance) ?? false
        allowStorageChanges = try c.decodeIfPresent(Bool.self, forKey: .allowStorageChanges) ?? false
        group = DatabaseGrouping.normalize(try c.decodeIfPresent(String.self, forKey: .group) ?? "")
        ssh = try c.decodeIfPresent(SSHSettings.self, forKey: .ssh) ?? SSHSettings()
        limits = try c.decodeIfPresent(AlertLimits.self, forKey: .limits) ?? AlertLimits()
    }
}

/// How to open a terminal on the database server. The password is NOT stored here (Keychain, `sshKeychainAccount`).
struct SSHSettings: Codable, Hashable {
    var enabled = false
    var host = ""            // empty = the database host
    var port = 22
    var username = ""
    var useKey = false       // log in with a private key (kept in the Keychain, `sshKeyKeychainAccount`) instead of a password

    init() {}
    private enum CodingKeys: String, CodingKey { case enabled, host, port, username, useKey }
    init(from decoder: Decoder) throws {          // databases saved before keys existed have no "useKey"
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        useKey = try c.decodeIfPresent(Bool.self, forKey: .useKey) ?? false
    }

    func effectiveHost(dbHost: String) -> String {
        let h = host.trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? dbHost.trimmingCharacters(in: .whitespaces) : h
    }

    /// Why the SSH setup cannot be used yet, or nil. Only checked when SSH is switched on.
    func validationProblem(dbHost: String, password: String, key: String = "") -> String? {
        guard enabled else { return nil }
        if effectiveHost(dbHost: dbHost).isEmpty { return "Enter the SSH host (or the database host)." }
        if !(1 ... 65535).contains(port) { return "The SSH port must be between 1 and 65535." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the SSH user name." }
        if useKey {
            do { _ = try SSHKeys.parse(key) } catch { return error.localizedDescription }
            return nil
        }
        if password.isEmpty { return "Enter the SSH password." }
        return nil
    }
}
