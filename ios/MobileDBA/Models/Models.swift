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

// MARK: - Replication (PostgreSQL)

enum Severity: String, Codable, Comparable {
    case ok, warning, critical

    private var rank: Int { self == .ok ? 0 : (self == .warning ? 1 : 2) }
    static func < (a: Severity, b: Severity) -> Bool { a.rank < b.rank }
}

struct ReplicaInfo: Codable, Identifiable, Hashable {
    let name: String
    let client: String?
    let state: String?
    let syncState: String?
    let sentLagBytes: Int64?
    let writeLagBytes: Int64?
    let flushLagBytes: Int64?
    let replayLagBytes: Int64?
    let writeLagSeconds: Double?
    let flushLagSeconds: Double?
    let replayLagSeconds: Double?
    let severity: Severity
    let issues: [String]

    var id: String { "\(name)|\(client ?? "")" }
}

struct SlotInfo: Codable, Identifiable, Hashable {
    let slotName: String
    let slotType: String
    let active: Bool
    let retainedBytes: Int64?
    let walStatus: String?
    let severity: Severity
    let issues: [String]

    var id: String { slotName }
}

struct StandbyInfo: Codable, Hashable {
    let receiverStatus: String?
    let senderHost: String?
    let replayLagSeconds: Double?
    let replayBacklogBytes: Int64?
    let replayPaused: Bool
    let severity: Severity
    let issues: [String]
}

struct ReplicationStatus: Codable {
    let role: String  // "primary" or "standby"
    let severity: Severity
    let replicas: [ReplicaInfo]
    let slots: [SlotInfo]
    let standby: StandbyInfo?
}

/// Binary units spelled like the gateway's own messages ("253.1 MiB"), so the app and the server text agree.
/// (ByteCountFormatter would say "MB" for a binary count, and "Zero KB" for 0.)
func formatBytes(_ n: Int64) -> String {
    var v = Double(n)
    for unit in ["B", "KiB", "MiB"] {
        if abs(v) < 1024 { return unit == "B" ? "\(Int(v)) B" : String(format: "%.1f %@", v, unit) }
        v /= 1024
    }
    return String(format: "%.1f GiB", v)
}
