import Foundation

enum DBKind: String, Codable {
    case postgres, oracle

    var label: String { self == .postgres ? "PostgreSQL" : "Oracle" }
    var icon: String { self == .postgres ? "externaldrive.connected.to.line.below" : "cylinder.split.1x2" }
}

struct Target: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let kind: DBKind
    let allowKill: Bool
}

struct DBSession: Codable, Identifiable, Hashable {
    let id: String
    let user: String?
    let database: String?
    let application: String?
    let client: String?
    let state: String?
    let waitEvent: String?
    let durationSeconds: Double?
    let query: String?
    let blockedBy: [String]
    let blocking: [String]

    var durationText: String { durationSeconds.map(formatDuration) ?? "-" }
}

func formatDuration(_ seconds: Double) -> String {
    let t = Int(seconds)
    if t >= 3600 { return "\(t / 3600)h \(t % 3600 / 60)m" }
    if t >= 60 { return "\(t / 60)m \(t % 60)s" }
    return "\(t)s"
}

/// A session in the blocking tree; `children` are the sessions it directly blocks.
struct LockNode: Codable, Identifiable, Hashable {
    let session: DBSession
    let children: [LockNode]
    let descendants: Int
    let maxWaitSeconds: Double
    let cycle: Bool

    var id: String { session.id }

    struct Row: Identifiable {
        let node: LockNode
        let depth: Int
        var id: String { node.id }
    }

    /// Depth-first rows, fully expanded, for rendering as an indented list.
    func flattened(depth: Int = 0) -> [Row] {
        [Row(node: self, depth: depth)] + children.flatMap { $0.flattened(depth: depth + 1) }
    }
}

enum KillMode: String, Codable, CaseIterable {
    case cancel, terminate
}

struct KillRequest: Codable {
    let mode: KillMode
    let confirm: Bool
    let dryRun: Bool
}

struct KillResult: Codable {
    let dryRun: Bool
    let executed: Bool
    let mode: String
    let session: DBSession?
    let message: String
}

// MARK: - Wait-event summary (PostgreSQL)

struct WaitEventRow: Codable, Identifiable, Hashable {
    let waitType: String
    let waitEvent: String
    let avgSessions: Double   // average sessions in this wait per sample
    let peakSessions: Int
    let percent: Double       // share of all active-session samples

    var id: String { "\(waitType)/\(waitEvent)" }
}

struct WaitTypeGroup: Codable, Identifiable, Hashable {
    let waitType: String
    let hint: String
    let avgSessions: Double
    let percent: Double
    let events: [WaitEventRow]

    var id: String { waitType }
}

struct WaitSummary: Codable {
    let samples: Int
    let intervalMs: Int
    let windowSeconds: Double
    let avgActiveSessions: Double
    let groups: [WaitTypeGroup]
}
