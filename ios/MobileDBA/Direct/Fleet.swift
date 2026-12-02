import Foundation
import PostgresNIO

// F42: every saved database side by side. What a person asks at the start of a shift: which are up, which version, how long since a restart, which is the
// primary, how big, how full the connection limit is, how old the transaction IDs are. A light read per database (PostgreSQL: one query; Oracle: the instance
// view the Health screen already uses), all in parallel, each with its own time limit, so one slow or dead database does not hold the rest back.

struct FleetInfo: Equatable, Sendable {
    var version: String?
    var uptimeSeconds: Double?
    var role: String?                 // "primary", "standby" (PostgreSQL), PRIMARY / PHYSICAL STANDBY (Oracle)
    var sizeBytes: Int64?
    var connections: Int?
    var maxConnections: Int?
    var xidAge: Int64?

    var connectionFraction: Double? { (maxConnections ?? 0) > 0 ? connections.map { Double($0) / Double(maxConnections!) } : nil }
}

struct FleetRow: Identifiable, Equatable {
    let id: UUID
    let name: String
    let kind: DBKind
    let group: String
    let level: DatabaseStatus.Level
    let summary: String
    let info: FleetInfo?
    let checkedAt: Date?
}

enum FleetSort: String, CaseIterable, Identifiable {
    case worst = "Worst first", name = "Name", size = "Size", connections = "Connections"
    var id: String { rawValue }
}

enum Fleet {
    /// Reads every database in parallel. A dead one is "unreachable" and has no details; it never holds the others back.
    /// The backends are made by the caller (Settings is main-actor state: the password is read from the Keychain on the main actor, not here).
    static func rows(for databases: [(DirectDatabase, Backend)]) async -> [FleetRow] {
        await withTaskGroup(of: FleetRow.self) { group in
            for (db, b) in databases {
                group.addTask {
                    let status = await b.status()
                    let info: FleetInfo? = status.level == .unreachable ? nil : await b.fleetInfo()
                    return FleetRow(id: db.id, name: db.name.isEmpty ? db.host : db.name, kind: db.kind, group: db.group, level: status.level, summary: status.summary, info: info, checkedAt: status.checkedAt)
                }
            }
            var out: [FleetRow] = []
            for await r in group { out.append(r) }
            return out
        }
    }

    static func rank(_ l: DatabaseStatus.Level) -> Int {
        switch l { case .critical: return 0; case .unreachable: return 1; case .warning: return 2; case .limited: return 3; case .checking: return 4; case .healthy: return 5 }
    }

    static func sorted(_ rows: [FleetRow], by sort: FleetSort) -> [FleetRow] {
        func byName(_ a: FleetRow, _ b: FleetRow) -> Bool { a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
        switch sort {
        case .worst: return rows.sorted { rank($0.level) != rank($1.level) ? rank($0.level) < rank($1.level) : byName($0, $1) }
        case .name: return rows.sorted(by: byName)
        case .size: return rows.sorted { ($0.info?.sizeBytes ?? -1) != ($1.info?.sizeBytes ?? -1) ? ($0.info?.sizeBytes ?? -1) > ($1.info?.sizeBytes ?? -1) : byName($0, $1) }
        case .connections: return rows.sorted { ($0.info?.connectionFraction ?? -1) != ($1.info?.connectionFraction ?? -1) ? ($0.info?.connectionFraction ?? -1) > ($1.info?.connectionFraction ?? -1) : byName($0, $1) }
        }
    }

    static func levelText(_ l: DatabaseStatus.Level) -> String {
        switch l { case .healthy: return "healthy"; case .warning: return "warning"; case .critical: return "critical"; case .unreachable: return "unreachable"; case .limited: return "limited"; case .checking: return "checking" }
    }

    /// For a handover note: names, levels and numbers, never hosts, users or error text.
    static func text(_ rows: [FleetRow], now: Date = Date()) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        var lines = ["MobileDBA fleet · \(f.string(from: now)) · \(rows.count) database\(rows.count == 1 ? "" : "s")"]
        let counts = Dictionary(grouping: rows, by: \.level).mapValues(\.count)
        let order: [DatabaseStatus.Level] = [.critical, .unreachable, .warning, .limited, .healthy, .checking]
        lines.append(order.compactMap { l in counts[l].map { "\($0) \(levelText(l))" } }.joined(separator: ", "))
        lines.append("")
        for r in sorted(rows, by: .worst) {
            var parts = ["\(r.name): \(levelText(r.level))"]
            if let v = r.info?.version { parts.append("\(r.kind.label) \(v)") } else { parts.append(r.kind.label) }
            if let role = r.info?.role { parts.append(role) }
            if let up = r.info?.uptimeSeconds { parts.append("up \(OracleHealth.duration(up))") }
            if let s = r.info?.sizeBytes { parts.append(formatBytes(s)) }
            if let c = r.info?.connections, let m = r.info?.maxConnections { parts.append("\(c)/\(m) connections") }
            lines.append("- " + parts.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }
}

extension PostgresDirect {
    static let fleetSQL = """
    SELECT current_setting('server_version')::text AS v, EXTRACT(EPOCH FROM now() - pg_postmaster_start_time())::float8 AS up, pg_is_in_recovery() AS rec,
           (SELECT COALESCE(sum(pg_database_size(oid)), 0) FROM pg_database WHERE datallowconn)::int8 AS size,
           (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')::int AS conns, current_setting('max_connections')::int AS maxc,
           (SELECT max(age(datfrozenxid)) FROM pg_database WHERE datallowconn)::int8 AS xid
    """

    static func fleetInfo(_ db: DirectDatabase, password: String) async throws -> FleetInfo {
        try await withConnection(db, password: password) { conn in
            let r = try await rows(conn, fleetSQL).first!
            var info = FleetInfo()
            info.version = ((try? r["v"].decode(String.self)) ?? "").split(separator: " ").first.map(String.init)
            info.uptimeSeconds = (try? r["up"].decode(Double?.self)) ?? nil
            info.role = ((try? r["rec"].decode(Bool.self)) ?? false) ? "standby" : "primary"
            info.sizeBytes = (try? r["size"].decode(Int64?.self)) ?? nil
            info.connections = (try? r["conns"].decode(Int?.self)) ?? nil
            info.maxConnections = (try? r["maxc"].decode(Int?.self)) ?? nil
            info.xidAge = (try? r["xid"].decode(Int64?.self)) ?? nil
            return info
        }
    }
}
