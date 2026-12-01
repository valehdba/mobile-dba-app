import Foundation

// The dot on each saved database on the home list: can the phone reach it, and is anything wrong? Pure model and rules here; the checks that
// read the databases are in PostgresHealth.swift (PostgreSQL) and OracleHealthQueries.swift (Oracle, the same checks as the Health screen
// without the slow dictionary scans).

struct DatabaseStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case checking
        case unreachable(String)     // could not connect or log in (the message says why)
        case limited(String)         // connected, but this user cannot read what the health check needs (the message says which grant)
        case checked
    }

    var kind: Kind = .checking
    var issues: [HealthIssue] = []
    var checkedAt: Date?

    enum Level: Equatable, Sendable { case checking, healthy, warning, critical, unreachable, limited }

    var level: Level {
        switch kind {
        case .checking: return .checking
        case .unreachable: return .unreachable
        case .limited: return .limited
        case .checked:
            switch issues.map(\.severity).max() ?? .ok {
            case .ok: return .healthy
            case .warning: return .warning
            case .critical: return .critical
            }
        }
    }

    /// One line for the row: the worst problem, or that all is well.
    var summary: String {
        switch kind {
        case .checking: return "Checking…"
        case let .unreachable(why): return "Unreachable: \(why)"
        case let .limited(why): return "Reachable. \(why)"
        case .checked:
            let ordered = issues.sorted { $0.severity > $1.severity }
            guard let top = ordered.first else { return "Healthy" }
            return ordered.count == 1 ? top.text : "\(top.text) (+\(ordered.count - 1) more)"
        }
    }

    static func from(error: Error) -> DatabaseStatus {
        if case let BackendError.privilege(message) = error { return DatabaseStatus(kind: .limited(message), checkedAt: Date()) }
        return DatabaseStatus(kind: .unreachable(reason(for: error)), checkedAt: Date())
    }

    /// A short reason for the row. The error text is the driver's detail followed by a plain-language hint when there is one (nothing listening,
    /// no answer, a TLS problem, SYS needing SYSDBA ...): the hint is what a person needs, so it wins. Otherwise the first line, clipped.
    static func reason(for error: Error) -> String {
        let lines = DirectErrors.describe(error).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var picked = lines.first ?? "unknown error"
        if lines.count > 1 {
            // "Oracle says: ORA-01017 ..." is the database's own answer and is never dropped; a hint after it is added. Driver detail is replaced by the hint.
            picked = picked.contains(" says: ") ? picked + " " + lines.last! : lines.last!
        }
        return picked.count > 160 ? String(picked.prefix(157)) + "..." : picked
    }
}

/// When to check again: on demand, but never more often than `minInterval`, so opening the list repeatedly does not hit every database each time.
enum StatusSchedule {
    static let minInterval: TimeInterval = 15
    static let autoInterval: TimeInterval = 60

    static func isDue(last: Date?, now: Date, force: Bool, minInterval: TimeInterval = StatusSchedule.minInterval) -> Bool {
        guard let last else { return true }
        return force ? now.timeIntervalSince(last) >= 1 : now.timeIntervalSince(last) >= minInterval
    }
}
