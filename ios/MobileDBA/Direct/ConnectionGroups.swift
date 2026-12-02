import Foundation

// F34: who is using the connections. The sessions the app already reads, grouped by user, application, client address or database, with how many are
// active, idle, and idle in a transaction, and for how long. Pure: it works from `DBSession` rows, so it is the same for PostgreSQL and Oracle.

enum ConnectionGrouping: String, CaseIterable, Identifiable {
    case user = "User", application = "Application", client = "Client", database = "Database"
    var id: String { rawValue }
}

enum ConnectionState: Equatable { case active, idle, idleInTransaction, other, unknown }

struct ConnectionGroup: Identifiable, Equatable {
    let key: String
    let sessions: [DBSession]
    var id: String { key }

    private func count(_ s: ConnectionState) -> Int { sessions.filter { ConnectionGroups.state($0) == s }.count }
    var total: Int { sessions.count }
    var active: Int { count(.active) }
    var idle: Int { count(.idle) }
    var idleInTransaction: Int { count(.idleInTransaction) }
    var other: Int { count(.other) + count(.unknown) }
    /// How long the longest idle-in-transaction session has been idle: it holds locks and stops vacuum.
    var oldestIdleInTransaction: Double? { sessions.filter { ConnectionGroups.state($0) == .idleInTransaction }.compactMap(\.durationSeconds).max() }
    var longestActive: Double? { sessions.filter { ConnectionGroups.state($0) == .active }.compactMap(\.durationSeconds).max() }
}

enum ConnectionGroups {
    static let none = "(none)"
    static let local = "local (socket)"

    static func state(_ s: DBSession) -> ConnectionState {
        guard let raw = s.state?.lowercased(), !raw.isEmpty else { return .unknown }       // not visible to this user
        if raw == "active" { return .active }
        if raw.hasPrefix("idle in transaction") { return .idleInTransaction }
        if raw == "idle" || raw == "inactive" { return .idle }                              // Oracle calls an idle session INACTIVE
        return .other
    }

    /// The client address without the netmask PostgreSQL appends ("10.0.0.5/32" is 10.0.0.5).
    static func clientKey(_ raw: String?) -> String {
        guard var c = raw?.trimmingCharacters(in: .whitespaces), !c.isEmpty else { return local }
        for suffix in ["/32", "/128"] where c.hasSuffix(suffix) { c.removeLast(suffix.count) }
        return c
    }

    static func key(_ s: DBSession, by g: ConnectionGrouping) -> String {
        func clean(_ v: String?) -> String { let t = v?.trimmingCharacters(in: .whitespaces) ?? ""; return t.isEmpty ? none : t }
        switch g {
        case .user: return clean(s.user)
        case .application: return clean(s.application)
        case .client: return clientKey(s.client)
        case .database: return clean(s.database)
        }
    }

    /// Biggest group first; ties by name.
    static func group(_ sessions: [DBSession], by g: ConnectionGrouping) -> [ConnectionGroup] {
        Dictionary(grouping: sessions) { key($0, by: g) }
            .map { ConnectionGroup(key: $0.key, sessions: $0.value) }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
    }

    struct Totals: Equatable {
        var total = 0, active = 0, idle = 0, idleInTransaction = 0, other = 0, unknown = 0
    }

    static func totals(_ sessions: [DBSession]) -> Totals {
        var t = Totals(); t.total = sessions.count
        for s in sessions {
            switch state(s) {
            case .active: t.active += 1
            case .idle: t.idle += 1
            case .idleInTransaction: t.idleInTransaction += 1
            case .other: t.other += 1
            case .unknown: t.unknown += 1
            }
        }
        return t
    }

    /// What deserves a sentence: a group using most of the connections, and sessions left idle in a transaction.
    static func findings(_ groups: [ConnectionGroup], totals: Totals, limit: Int?) -> [String] {
        var out: [String] = []
        if let limit, limit > 0 {
            let free = max(0, limit - totals.total)
            out.append("\(totals.total) of \(limit) connections in use (\(Int((Double(totals.total) / Double(limit) * 100).rounded())) %), \(free) free.")
            if let top = groups.first, groups.count > 1, Double(top.total) / Double(limit) >= 0.4 {
                out.append("\(top.key) holds \(Int((Double(top.total) / Double(limit) * 100).rounded())) % of all the connections the server allows.")
            }
        }
        let stuck = groups.filter { ($0.oldestIdleInTransaction ?? 0) >= 300 }
        if let worst = stuck.max(by: { ($0.oldestIdleInTransaction ?? 0) < ($1.oldestIdleInTransaction ?? 0) }) {
            out.append("\(worst.key) has \(worst.idleInTransaction) session\(worst.idleInTransaction == 1 ? "" : "s") idle in a transaction, the oldest for \(formatDuration(worst.oldestIdleInTransaction ?? 0)): it holds locks and stops vacuum.")
        }
        if totals.unknown > 0 {
            out.append("\(totals.unknown) session\(totals.unknown == 1 ? "" : "s") of other users show no state: this user needs pg_monitor to see what they are doing.")
        }
        return out
    }
}
