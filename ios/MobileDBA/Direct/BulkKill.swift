import Foundation

/// F14: pick sessions by a rule instead of one by one. Pure logic: the screen shows the exact sessions and the exact SQL before anything runs,
/// and the same rule is evaluated again on a fresh session list right before the kill, so a session that changed in the meantime is left alone.
/// Background processes never appear here at all (the session queries list only PostgreSQL `client backend` and Oracle `type = 'USER'`).
enum BulkRule: String, CaseIterable, Identifiable, Sendable {
    case idleInTransaction, idle, longActive
    var id: String { rawValue }

    var label: String {
        switch self {
        case .idleInTransaction: return "Idle in transaction"
        case .idle: return "Idle (not in a transaction)"
        case .longActive: return "Running a query"
        }
    }

    /// A long query is cancelled (the connection survives); idle sessions have nothing to cancel, so they are ended.
    var mode: KillMode { self == .longActive ? .cancel : .terminate }

    /// "Idle in transaction" exists only on PostgreSQL.
    static func choices(for kind: DBKind) -> [BulkRule] { kind == .postgres ? allCases : allCases.filter { $0 != .idleInTransaction } }

    var stateFilter: SessionStateFilter {
        switch self {
        case .idleInTransaction: return .idleInTransaction
        case .idle: return .inactive
        case .longActive: return .active
        }
    }
}

struct BulkCriteria: Equatable, Sendable {
    var rule: BulkRule = .idleInTransaction
    var minMinutes: Int = 30
    /// Empty means any user. Compared case-insensitively.
    var user: String = ""
    var cap: Int = BulkKill.defaultCap
    var kind: DBKind = .postgres

    func matches(_ s: DBSession) -> Bool {
        guard rule.stateFilter.matches(s) else { return false }
        guard let age = s.durationSeconds, age >= Double(minMinutes) * 60 else { return false }   // unknown age: never matched
        let u = user.trimmingCharacters(in: .whitespaces)
        if !u.isEmpty, (s.user ?? "").caseInsensitiveCompare(u) != .orderedSame { return false }
        return true
    }
}

enum BulkKill {
    static let defaultCap = 10
    static let maxCap = 50
    static let minMinutesAllowed = 1
    static let maxMinutesAllowed = 24 * 60

    struct Plan: Equatable {
        let sessions: [DBSession]       // what would be ended, oldest first, at most `cap`
        let totalMatching: Int          // may be more than shown
        let blockers: Int               // picked sessions that others are waiting on
        let sql: String                 // one statement per session, exactly what will run
        var cappedOff: Int { totalMatching - sessions.count }
    }

    /// Validation of what the user typed; nil means fine.
    static func problem(_ c: BulkCriteria) -> String? {
        if c.minMinutes < minMinutesAllowed || c.minMinutes > maxMinutesAllowed { return "Minutes must be between \(minMinutesAllowed) and \(maxMinutesAllowed)." }
        if c.cap < 1 || c.cap > maxCap { return "The limit must be between 1 and \(maxCap) sessions." }
        let u = c.user.trimmingCharacters(in: .whitespaces)
        if u.count > 128 || u.contains(where: { $0.isNewline }) { return "That user name is not valid." }
        return nil
    }

    /// nil when the criteria are invalid.
    static func plan(_ sessions: [DBSession], _ c: BulkCriteria) -> Plan? {
        guard problem(c) == nil else { return nil }
        let matching = sessions.filter(c.matches).sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
        let picked = Array(matching.prefix(c.cap))
        let lines = picked.compactMap { KillScript.make(kind: c.kind, mode: c.rule.mode, sessionID: $0.id)?.sql }
        return Plan(sessions: picked, totalMatching: matching.count, blockers: picked.filter { !$0.blocking.isEmpty }.count, sql: lines.joined(separator: "\n"))
    }

    /// Sessions from the preview that still match on a fresh list: the only ones that may be touched.
    static func stillMatching(_ preview: [DBSession], fresh: [DBSession], _ c: BulkCriteria) -> [DBSession] {
        let current = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return preview.filter { p in current[p.id].map(c.matches) ?? false }
    }
}
