import Foundation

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

/// A database the user added in Settings, reached straight from the phone (no gateway). The password is NOT part of this
/// struct: it lives in the iOS Keychain under `keychainAccount`.
struct DirectDatabase: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var kind: DBKind = .postgres
    var host = ""
    var port = 5432
    var database = ""            // PostgreSQL database name, or the Oracle service name (or SID)
    var oracleUsesSID = false
    var username = ""
    var tls: TLSMode = .off
    var allowKill = false

    var keychainAccount: String { "dbpw.\(id.uuidString)" }
    var targetId: String { "direct-\(id.uuidString)" }
    static let targetPrefix = "direct-"

    var defaultPort: Int { kind == .postgres ? 5432 : 1521 }
    var databaseLabel: String { kind == .postgres ? "Database name" : (oracleUsesSID ? "SID" : "Service name") }

    /// How the rest of the app sees it: just another target.
    var asTarget: Target {
        Target(id: targetId, name: name.isEmpty ? host : name, kind: kind, allowKill: allowKill, killRequiresProof: false)
    }

    var summary: String { "\(kind.label) · \(host):\(port)/\(database)" }

    /// Why this entry cannot be saved yet, or nil.
    func validationProblem(password: String) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the host or IP address." }
        if !(1 ... 65535).contains(port) { return "The port must be between 1 and 65535." }
        if database.trimmingCharacters(in: .whitespaces).isEmpty { return kind == .postgres ? "Enter the database name." : "Enter the service name." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the user name." }
        if password.isEmpty { return "Enter the password." }
        return nil
    }
}

enum BackendError: LocalizedError {
    case unsupported(String)
    case timeout(Double)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case let .unsupported(what): return what
        case let .timeout(s): return "The database did not answer within \(Int(s)) seconds."
        case let .invalid(what): return what
        }
    }
}
