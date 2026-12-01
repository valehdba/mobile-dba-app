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

    var durationText: String {
        guard let s = durationSeconds else { return "-" }
        let t = Int(s)
        if t >= 3600 { return "\(t / 3600)h \(t % 3600 / 60)m" }
        if t >= 60 { return "\(t / 60)m \(t % 60)s" }
        return "\(t)s"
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
