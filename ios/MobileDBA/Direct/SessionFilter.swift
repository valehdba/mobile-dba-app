import Foundation

/// Which sessions a list shows, by what they are doing. The same menu serves both engines: PostgreSQL says `active` / `idle` /
/// `idle in transaction`, Oracle says `active` / `inactive` (lower-cased by the row mapping).
enum SessionStateFilter: String, CaseIterable, Identifiable, Sendable {
    case all, active, inactive, idleInTransaction

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .active: return "Active"
        case .inactive: return "Inactive"
        case .idleInTransaction: return "Idle in transaction"
        }
    }

    /// "Idle in transaction" exists only on PostgreSQL; offering it on Oracle would always show nothing.
    static func choices(for kind: DBKind) -> [SessionStateFilter] {
        kind == .postgres ? allCases : allCases.filter { $0 != .idleInTransaction }
    }

    func matches(_ session: DBSession) -> Bool {
        let state = (session.state ?? "").lowercased()
        switch self {
        case .all: return true
        case .active: return state == "active"
        case .inactive: return state == "idle" || state == "inactive"
        case .idleInTransaction: return state.hasPrefix("idle in transaction")   // includes "(aborted)"
        }
    }
}

enum SessionFilter {
    static func apply(_ sessions: [DBSession], _ filter: SessionStateFilter) -> [DBSession] {
        filter == .all ? sessions : sessions.filter(filter.matches)
    }

    /// How many sessions each choice would show, for the numbers in the menu.
    static func counts(_ sessions: [DBSession]) -> [SessionStateFilter: Int] {
        Dictionary(uniqueKeysWithValues: SessionStateFilter.allCases.map { ($0, sessions.filter($0.matches).count) })
    }
}
