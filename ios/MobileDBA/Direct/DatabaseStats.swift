import Foundation
import PostgresNIO

// F52: every database of the server side by side, from pg_stat_database: size, connections against the per-database limit, how much is read from cache,
// how many transactions roll back, temp files (queries spilling to disk), deadlocks, checksum failures and how old the oldest transaction ID is. The counters
// are cumulative since the statistics were reset, so the screen says since when. Read-only. PostgreSQL only.

struct PGDatabaseStat: Identifiable, Equatable, Sendable {
    let name: String
    let sizeBytes: Int64?               // nil when this user may not connect to it
    let backends: Int
    let connectionLimit: Int            // -1: none
    let commits: Int64
    let rollbacks: Int64
    let blocksHit: Int64
    let blocksRead: Int64
    let tempFiles: Int64
    let tempBytes: Int64
    let deadlocks: Int64
    let checksumFailures: Int64?        // nil: checksums are off
    let xidAge: Int64?
    let statsReset: Date?
    var id: String { name }

    var cacheHitRatio: Double? { blocksHit + blocksRead > 0 ? Double(blocksHit) / Double(blocksHit + blocksRead) : nil }
    var rollbackRatio: Double? { commits + rollbacks > 0 ? Double(rollbacks) / Double(commits + rollbacks) : nil }
}

enum DatabaseStatRules {
    /// What needs attention, worst first. Pure.
    static func findings(_ dbs: [PGDatabaseStat], limits: AlertLimits = .standard) -> [HealthIssue] {
        let l = limits.clamped
        var out: [HealthIssue] = []
        for d in dbs {
            if let c = d.checksumFailures, c > 0 {
                out.append(HealthIssue(severity: .critical, text: "\(d.name): \(c) data page checksum failure\(c == 1 ? "" : "s"): data on disk was damaged. Check the storage and restore from a backup if needed."))
            }
            if let age = d.xidAge {
                if age >= Int64(l.xidCriticalMillions) * 1_000_000 { out.append(HealthIssue(severity: .critical, text: "\(d.name): the oldest transaction ID is \(XIDForecast.age(age)) old: close to wraparound.")) }
                else if age >= Int64(l.xidWarnMillions) * 1_000_000 { out.append(HealthIssue(severity: .warning, text: "\(d.name): the oldest transaction ID is \(XIDForecast.age(age)) old.")) }
            }
            if d.connectionLimit > 0, d.backends * 100 >= d.connectionLimit * 90 {
                out.append(HealthIssue(severity: d.backends >= d.connectionLimit ? .critical : .warning, text: "\(d.name): \(d.backends) of \(d.connectionLimit) connections allowed for this database are in use."))
            }
            if d.deadlocks > 0 {
                out.append(HealthIssue(severity: d.deadlocks >= 20 ? .critical : .warning, text: "\(d.name): \(d.deadlocks) deadlock\(d.deadlocks == 1 ? "" : "s") since the statistics were reset: two sessions waited for each other and one was cancelled. The server log has the statements."))
            }
            if let rr = d.rollbackRatio, d.commits + d.rollbacks >= 10_000, rr >= 0.25 {
                out.append(HealthIssue(severity: .warning, text: "\(d.name): \(Int((rr * 100).rounded())) % of the transactions are rolled back: the application is failing or retrying a lot."))
            }
            if let hit = d.cacheHitRatio, d.blocksHit + d.blocksRead >= 100_000, hit < 0.90 {
                out.append(HealthIssue(severity: hit < 0.80 ? .critical : .warning, text: "\(d.name): only \(Int((hit * 100).rounded())) % of the reads come from the cache (shared_buffers): the working set does not fit, or big scans flush it."))
            }
            if d.tempBytes >= 1 << 30 {
                out.append(HealthIssue(severity: .warning, text: "\(d.name): queries have spilled \(formatBytes(d.tempBytes)) to temporary files (\(compactCount(d.tempFiles)) files): sorts or hashes do not fit in work_mem."))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static let databaseStatsSQL = """
    SELECT d.datname::text AS name,
           CASE WHEN has_database_privilege(d.datname, 'CONNECT') THEN pg_database_size(d.datname) END::int8 AS size,
           d.numbackends::int4 AS backends, db.datconnlimit::int4 AS connlimit,
           d.xact_commit::int8 AS commits, d.xact_rollback::int8 AS rollbacks, d.blks_hit::int8 AS hit, d.blks_read::int8 AS read,
           d.temp_files::int8 AS tfiles, d.temp_bytes::int8 AS tbytes, d.deadlocks::int8 AS deadlocks, d.checksum_failures::int8 AS csum,
           age(db.datfrozenxid)::int8 AS xage, d.stats_reset AS reset
      FROM pg_stat_database d JOIN pg_database db ON db.oid = d.datid
     WHERE d.datname IS NOT NULL AND NOT db.datistemplate AND db.datallowconn
     ORDER BY 2 DESC NULLS LAST, 1 LIMIT 100
    """

    static func databaseStats(_ db: DirectDatabase, password: String) async throws -> [PGDatabaseStat] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, databaseStatsSQL).compactMap { r in
                guard let name = try? r["name"].decode(String.self) else { return nil }
                func i(_ k: String) -> Int64 { ((try? r[k].decode(Int64?.self)) ?? nil) ?? 0 }
                return PGDatabaseStat(name: name, sizeBytes: (try? r["size"].decode(Int64?.self)) ?? nil, backends: Int(i("backends")), connectionLimit: Int(i("connlimit")),
                                      commits: i("commits"), rollbacks: i("rollbacks"), blocksHit: i("hit"), blocksRead: i("read"), tempFiles: i("tfiles"), tempBytes: i("tbytes"),
                                      deadlocks: i("deadlocks"), checksumFailures: (try? r["csum"].decode(Int64?.self)) ?? nil, xidAge: (try? r["xage"].decode(Int64?.self)) ?? nil,
                                      statsReset: (try? r["reset"].decode(Date?.self)) ?? nil)
            }
        }
    }
}
