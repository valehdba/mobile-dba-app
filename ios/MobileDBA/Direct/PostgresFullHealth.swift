import Foundation
import PostgresNIO

// The PostgreSQL Health screen: the quick checks behind the status dot (PostgresHealth.swift) plus the slower ones. Read-only. Pure model and rules
// first; the queries run on one connection (replication, which has its own function, uses a second).

struct PGConnections: Equatable, Sendable {
    var active = 0, idle = 0, idleInTransaction = 0, other = 0
    var total: Int { active + idle + idleInTransaction + other }
}

struct PGDatabaseAge: Equatable, Identifiable, Sendable {
    let name: String
    let xidAge: Int64
    let sizeBytes: Int64?
    var id: String { name }
    /// How far this database is from transaction ID wraparound (about 2,100 million).
    var wraparoundFraction: Double { min(1, Double(xidAge) / 2_100_000_000) }
}

struct PGDeadTable: Equatable, Identifiable, Sendable {
    let schema: String
    let table: String
    let live: Int64
    let dead: Int64
    let lastAutovacuum: Date?
    var id: String { "\(schema).\(table)" }
    var deadFraction: Double { live + dead > 0 ? Double(dead) / Double(live + dead) : 0 }
}

struct PostgresFullHealth: Sendable {
    let version: String
    let startedAt: Date?
    let uptimeSeconds: Double
    let quick: PostgresQuick
    let connections: PGConnections
    let databases: [PGDatabaseAge]            // the oldest few, by transaction ID age
    let oldestTransactionSeconds: Double?
    let preparedTransactions: Int
    let oldestPreparedSeconds: Double?
    let cacheHitFraction: Double?
    let blocksRead: Int64                      // blocks read from disk plus hits: how much the cache ratio rests on
    let deadlocks: Int64
    let deadTables: [PGDeadTable]
    let autovacuumOn: Bool
    let walBytes: Int64?
    let replication: ReplicationStatus?
    let seesAllSessions: Bool                  // false: pg_stat_activity hides other users' sessions from this user
}

extension PostgresHealth {
    struct FullThresholds: Sendable {
        var base = Thresholds()
        var oldestTransactionWarn = 3600.0, oldestTransactionCritical = 6 * 3600.0
        var preparedWarn = 3600.0, preparedCritical = 24 * 3600.0
        var cacheHitWarn = 0.90, cacheMinBlocks: Int64 = 100_000
        var deadFractionWarn = 0.20, deadMinWarn: Int64 = 10_000, deadFractionCritical = 0.50, deadMinCritical: Int64 = 100_000
    }

    static func assess(_ h: PostgresFullHealth, _ t: FullThresholds = FullThresholds()) -> [HealthIssue] {
        var out = assess(h.quick, t.base)
        if let age = h.oldestTransactionSeconds, age >= t.oldestTransactionWarn {
            out.append(HealthIssue(severity: age >= t.oldestTransactionCritical ? .critical : .warning,
                                   text: "The oldest open transaction is \(OracleHealth.duration(age)) old: it holds back vacuum, so dead rows pile up."))
        }
        if h.preparedTransactions > 0, let age = h.oldestPreparedSeconds, age >= t.preparedWarn {
            out.append(HealthIssue(severity: age >= t.preparedCritical ? .critical : .warning,
                                   text: "\(h.preparedTransactions) prepared transaction\(h.preparedTransactions == 1 ? "" : "s") left open for \(OracleHealth.duration(age)): they keep their locks and block vacuum until someone commits or rolls them back."))
        }
        if !h.autovacuumOn {
            out.append(HealthIssue(severity: .warning, text: "Autovacuum is switched off: dead rows and old transaction IDs are no longer cleaned up on their own."))
        }
        if let hit = h.cacheHitFraction, h.blocksRead >= t.cacheMinBlocks, hit < t.cacheHitWarn {
            out.append(HealthIssue(severity: .warning, text: "Only \(Int((hit * 100).rounded())) % of block requests are served from memory (since statistics were last reset): the working set may not fit in shared_buffers."))
        }
        if let worst = h.deadTables.filter({ $0.dead >= t.deadMinWarn && $0.deadFraction >= t.deadFractionWarn }).max(by: { $0.dead < $1.dead }) {
            let critical = worst.dead >= t.deadMinCritical && worst.deadFraction >= t.deadFractionCritical
            let more = h.deadTables.filter { $0.id != worst.id && $0.dead >= t.deadMinWarn && $0.deadFraction >= t.deadFractionWarn }.count
            out.append(HealthIssue(severity: critical ? .critical : .warning,
                                   text: "\(worst.id) is \(Int((worst.deadFraction * 100).rounded())) % dead rows (\(worst.dead) rows)" + (more > 0 ? ", and \(more) more tables need vacuum." : ": it needs a vacuum.")))
        }
        if let r = h.replication, r.severity != .ok {
            let first = replicationDetail(r)
            out.append(HealthIssue(severity: r.severity, text: "Replication: \(first)"))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// What is wrong with replication, in one phrase: the first standby, slot or standby-side problem.
    static func replicationDetail(_ r: ReplicationStatus) -> String {
        if let replica = r.replicas.first(where: { $0.severity != .ok }) { return "standby \(replica.name): " + replica.issues.joined(separator: "; ") }
        if let slot = r.slots.first(where: { $0.severity != .ok }) { return "slot \(slot.slotName): " + slot.issues.joined(separator: "; ") }
        if let standby = r.standby, standby.severity != .ok { return "this standby: " + standby.issues.joined(separator: "; ") }
        return "see the Replication screen"
    }

    static func overall(_ h: PostgresFullHealth, _ t: FullThresholds = FullThresholds()) -> Severity { assess(h, t).map(\.severity).max() ?? .ok }

    /// Reads everything on one connection (replication on a second). A part the user may not read is left out, not fatal.
    static func full(_ db: DirectDatabase, password: String) async throws -> PostgresFullHealth {
        let (head, quick) = try await PostgresDirect.withConnection(db, password: password) { conn -> (PostgresFullHealth, PostgresQuick) in
            let q = try await quick(on: conn)
            func rows(_ sql: String) async -> [PostgresRandomAccessRow] { (try? await PostgresDirect.rows(conn, sql)) ?? [] }

            let server = try await PostgresDirect.rows(conn, """
            SELECT version() AS version, pg_postmaster_start_time() AS started, current_setting('autovacuum') AS autovac,
                   EXTRACT(EPOCH FROM now() - pg_postmaster_start_time())::float8 AS uptime,
                   (SELECT rolsuper OR pg_has_role(current_user, 'pg_read_all_stats', 'member') FROM pg_roles WHERE rolname = current_user) AS sees_all
            """).first!
            var conns = PGConnections()
            for r in await rows("SELECT coalesce(state, 'other') AS state, count(*)::int AS n FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1") {
                let n = (try? r["n"].decode(Int.self)) ?? 0
                switch (try? r["state"].decode(String.self)) ?? "other" {
                case "active": conns.active += n
                case "idle": conns.idle += n
                case let s where s.hasPrefix("idle in transaction"): conns.idleInTransaction += n
                default: conns.other += n
                }
            }
            let ages = await rows("""
            SELECT d.datname AS name, d.age AS age, pg_database_size(d.datname)::int8 AS size
              FROM (SELECT datname, age(datfrozenxid)::int8 AS age FROM pg_database WHERE datallowconn ORDER BY 2 DESC LIMIT 5) d
            """).compactMap { r -> PGDatabaseAge? in
                guard let name = try? r["name"].decode(String.self), let age = try? r["age"].decode(Int64.self) else { return nil }
                return PGDatabaseAge(name: name, xidAge: age, sizeBytes: (try? r["size"].decode(Int64?.self)) ?? nil)
            }
            let xact = await rows("SELECT max(EXTRACT(EPOCH FROM now() - xact_start))::float8 AS age FROM pg_stat_activity WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid()").first
            let prepared = await rows("SELECT count(*)::int AS n, max(EXTRACT(EPOCH FROM now() - prepared))::float8 AS age FROM pg_prepared_xacts").first
            let stats = await rows("SELECT sum(blks_hit)::int8 AS hit, sum(blks_read)::int8 AS read, sum(deadlocks)::int8 AS dl FROM pg_stat_database").first
            let hit = (try? stats?["hit"].decode(Int64?.self)) ?? nil, read = (try? stats?["read"].decode(Int64?.self)) ?? nil
            let dead = await rows("""
            SELECT schemaname AS s, relname AS t, n_live_tup::int8 AS live, n_dead_tup::int8 AS dead, last_autovacuum AS lav
              FROM pg_stat_user_tables WHERE n_dead_tup > 0 ORDER BY n_dead_tup DESC LIMIT 5
            """).compactMap { r -> PGDeadTable? in
                guard let s = try? r["s"].decode(String.self), let t = try? r["t"].decode(String.self),
                      let live = try? r["live"].decode(Int64.self), let dead = try? r["dead"].decode(Int64.self) else { return nil }
                return PGDeadTable(schema: s, table: t, live: live, dead: dead, lastAutovacuum: (try? r["lav"].decode(Date?.self)) ?? nil)
            }
            let wal = await rows("SELECT sum(size)::int8 AS bytes FROM pg_ls_waldir()").first
            let total = (hit ?? 0) + (read ?? 0)
            let head = PostgresFullHealth(
                version: (try server["version"].decode(String.self)).split(separator: " ").prefix(2).joined(separator: " "),
                startedAt: try server["started"].decode(Date?.self), uptimeSeconds: try server["uptime"].decode(Double.self), quick: q, connections: conns,
                databases: ages, oldestTransactionSeconds: (try? xact?["age"].decode(Double?.self)) ?? nil,
                preparedTransactions: (try? prepared?["n"].decode(Int.self)) ?? 0, oldestPreparedSeconds: (try? prepared?["age"].decode(Double?.self)) ?? nil,
                cacheHitFraction: total > 0 ? Double(hit ?? 0) / Double(total) : nil, blocksRead: total,
                deadlocks: ((try? stats?["dl"].decode(Int64?.self)) ?? nil) ?? 0, deadTables: dead,
                autovacuumOn: (try server["autovac"].decode(String.self)) == "on", walBytes: (try? wal?["bytes"].decode(Int64?.self)) ?? nil,
                replication: nil, seesAllSessions: ((try? server["sees_all"].decode(Bool?.self)) ?? nil) ?? true)
            return (head, q)
        }
        let replication = try? await PostgresDirect.replication(db, password: password)
        return PostgresFullHealth(version: head.version, startedAt: head.startedAt, uptimeSeconds: head.uptimeSeconds, quick: quick, connections: head.connections,
                                  databases: head.databases, oldestTransactionSeconds: head.oldestTransactionSeconds, preparedTransactions: head.preparedTransactions,
                                  oldestPreparedSeconds: head.oldestPreparedSeconds, cacheHitFraction: head.cacheHitFraction, blocksRead: head.blocksRead,
                                  deadlocks: head.deadlocks, deadTables: head.deadTables, autovacuumOn: head.autovacuumOn, walBytes: head.walBytes,
                                  replication: replication, seesAllSessions: head.seesAllSessions)
    }
}
