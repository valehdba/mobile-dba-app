import Foundation
import PostgresNIO

/// The quick PostgreSQL checks behind the status dot (the full Health screen builds on the same rules). All thresholds are fixed and unit-tested.
struct PostgresQuick: Equatable, Sendable {
    let connections: Int                 // client backends
    let maxConnections: Int
    let idleInTransactionSeconds: Double? // the oldest idle-in-transaction session
    let blockedCount: Int
    let longestBlockedSeconds: Double?
    let oldestXidAge: Int64?             // max(age(datfrozenxid)): wraparound is at about 2.1 billion
    let archiverFailures: Int64
    let lastFailure: Date?
    let lastArchived: Date?
    let inRecovery: Bool

    var archiverFailing: Bool {
        guard let lastFailure else { return false }
        return lastArchived.map { lastFailure > $0 } ?? true
    }
}

enum PostgresHealth {
    struct Thresholds: Sendable {
        var connectionsWarn = 0.80, connectionsCritical = 0.90
        var idleInTransactionWarn = 300.0, idleInTransactionCritical = 1800.0
        var blockedWarn = 30.0, blockedCritical = 300.0
        var xidWarn: Int64 = 1_000_000_000, xidCritical: Int64 = 1_500_000_000
    }

    static func assess(_ q: PostgresQuick, _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        if q.maxConnections > 0 {
            let f = Double(q.connections) / Double(q.maxConnections)
            if f >= t.connectionsWarn {
                out.append(HealthIssue(severity: f >= t.connectionsCritical ? .critical : .warning,
                                       text: "Connections: \(q.connections) of \(q.maxConnections) (\(Int(f * 100)) %). New connections fail at the limit."))
            }
        }
        if let idle = q.idleInTransactionSeconds, idle >= t.idleInTransactionWarn {
            out.append(HealthIssue(severity: idle >= t.idleInTransactionCritical ? .critical : .warning,
                                   text: "A session has been idle in a transaction for \(OracleHealth.duration(idle)): it holds locks and stops vacuum."))
        }
        if q.blockedCount > 0, let wait = q.longestBlockedSeconds, wait >= t.blockedWarn {
            out.append(HealthIssue(severity: wait >= t.blockedCritical ? .critical : .warning,
                                   text: "\(q.blockedCount) blocked session\(q.blockedCount == 1 ? "" : "s"), the longest waiting \(OracleHealth.duration(wait))."))
        }
        if let age = q.oldestXidAge, age >= t.xidWarn {
            out.append(HealthIssue(severity: age >= t.xidCritical ? .critical : .warning,
                                   text: "Transaction IDs are \(age / 1_000_000) million old: vacuum must freeze them before about 2,100 million, or the database stops accepting writes."))
        }
        if q.archiverFailing {
            out.append(HealthIssue(severity: .critical, text: "WAL archiving is failing (\(q.archiverFailures) failures): pg_wal keeps growing until the disk is full."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// The dot: the quick checks and the quiet-failure checks (F27) on one connection, judged by this database's own limits (F28).
    static func statusIssues(_ db: DirectDatabase, password: String, limits: AlertLimits) async throws -> [HealthIssue] {
        try await PostgresDirect.withConnection(db, password: password) { conn in
            let q = try await quick(on: conn)
            let risks = await PostgresRisks.read(on: conn, limits: limits)
            let partitions = PartitionRules.findings(await PostgresDirect.partitionStatus(on: conn))          // F61: a table about to run out of partitions is a finding like any other
            return (assess(q, limits.postgres) + PostgresRisks.assess(risks, limits) + partitions).sorted { $0.severity > $1.severity }
        }
    }

    static func quick(_ db: DirectDatabase, password: String) async throws -> PostgresQuick {
        try await PostgresDirect.withConnection(db, password: password) { conn in try await quick(on: conn) }
    }

    static func quick(on conn: PostgresConnection) async throws -> PostgresQuick {
            let a = try await PostgresDirect.rows(conn, """
            SELECT count(*) FILTER (WHERE backend_type = 'client backend')::int AS conns,
                   current_setting('max_connections')::int AS max_conns,
                   max(EXTRACT(EPOCH FROM now() - state_change)) FILTER (WHERE state LIKE 'idle in transaction%')::float8 AS idle_tx,
                   count(*) FILTER (WHERE cardinality(pg_blocking_pids(pid)) > 0)::int AS blocked,
                   max(EXTRACT(EPOCH FROM now() - query_start)) FILTER (WHERE cardinality(pg_blocking_pids(pid)) > 0)::float8 AS blocked_wait
              FROM pg_stat_activity
            """).first!
            let xid = try await PostgresDirect.rows(conn, "SELECT max(age(datfrozenxid))::int8 AS age FROM pg_database").first
            let arch = try await PostgresDirect.rows(conn, "SELECT failed_count::int8 AS failed, last_failed_time AS last_failed, last_archived_time AS last_ok FROM pg_stat_archiver").first
            let recovery = try await PostgresDirect.rows(conn, "SELECT pg_is_in_recovery() AS r").first
            return PostgresQuick(
                connections: try a["conns"].decode(Int.self), maxConnections: try a["max_conns"].decode(Int.self),
                idleInTransactionSeconds: try a["idle_tx"].decode(Double?.self), blockedCount: try a["blocked"].decode(Int.self),
                longestBlockedSeconds: try a["blocked_wait"].decode(Double?.self),
                oldestXidAge: try xid?["age"].decode(Int64?.self) ?? nil,
                archiverFailures: try arch?["failed"].decode(Int64.self) ?? 0, lastFailure: try arch?["last_failed"].decode(Date?.self) ?? nil,
                lastArchived: try arch?["last_ok"].decode(Date?.self) ?? nil, inRecovery: try recovery?["r"].decode(Bool.self) ?? false)
    }
}
