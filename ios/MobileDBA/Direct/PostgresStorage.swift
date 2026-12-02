import Foundation
import PostgresNIO

// F6: where the space goes in a PostgreSQL server: the biggest databases and tables, tables that need a vacuum, and indexes nobody uses.
// Read-only. Table and index figures are for the database the app is connected to (PostgreSQL cannot look into another database).

struct PGSizedDatabase: Equatable, Identifiable, Sendable {
    let name: String
    let bytes: Int64
    var id: String { name }
}

struct PGSizedTable: Equatable, Identifiable, Sendable {
    let schema: String
    let table: String
    let totalBytes: Int64       // table + indexes + TOAST
    let tableBytes: Int64       // the heap alone
    let indexBytes: Int64
    let live: Int64?
    let dead: Int64?
    let lastVacuum: Date?       // the later of manual and automatic
    var id: String { "\(schema).\(table)" }
    var name: String { id }
    var deadFraction: Double? {
        guard let live, let dead, live + dead > 0 else { return nil }
        return Double(dead) / Double(live + dead)
    }
}

struct PGUnusedIndex: Equatable, Identifiable, Sendable {
    let schema: String
    let table: String
    let index: String
    let bytes: Int64
    let scans: Int64
    var id: String { "\(schema).\(index)" }
}

struct PostgresStorage: Sendable {
    let databaseName: String
    let databases: [PGSizedDatabase]
    let tables: [PGSizedTable]               // biggest first
    let unusedIndexes: [PGUnusedIndex]       // biggest first
    let statsSince: Date?                    // when this database's statistics were last reset: "unused" only means "unused since then"
}

enum StorageRules {
    /// Tables worth a vacuum: a real share of dead rows and enough of them to matter. Worst first.
    static func needVacuum(_ tables: [PGSizedTable], minDead: Int64 = 1_000, minFraction: Double = 0.10) -> [PGSizedTable] {
        tables.filter { ($0.dead ?? 0) >= minDead && ($0.deadFraction ?? 0) >= minFraction }
            .sorted { ($0.dead ?? 0) > ($1.dead ?? 0) }
    }

    /// An index is a candidate for dropping only if it was never scanned, is not what enforces a constraint, and is big enough to matter.
    /// (The query already excludes unique and primary-key indexes; this keeps the size and scan rules testable.)
    static func isUnusedCandidate(scans: Int64, bytes: Int64, unique: Bool, primary: Bool, minBytes: Int64 = 1 << 20) -> Bool {
        scans == 0 && !unique && !primary && bytes >= minBytes
    }

    /// Reclaimable space if every unused index went away (a number to think about, never an instruction).
    static func unusedTotal(_ idx: [PGUnusedIndex]) -> Int64 { idx.reduce(0) { $0 + $1.bytes } }

    /// What to say about the age of the statistics behind "unused".
    static func statsNote(since: Date?, now: Date = Date()) -> String {
        guard let since else { return "Unknown how long statistics have been collected: an index may only look unused because they were reset recently." }
        let days = Int(now.timeIntervalSince(since) / 86400)
        if days < 7 { return "Statistics were reset only \(max(days, 0)) day\(days == 1 ? "" : "s") ago: wait longer before trusting the unused list." }
        return "Counted over the last \(days) days of statistics. An index used only by a monthly job can still look unused."
    }

    /// Share of the database's size, 0...1.
    static func share(_ part: Int64, of whole: Int64) -> Double { whole > 0 ? min(1, max(0, Double(part) / Double(whole))) : 0 }
}

extension PostgresStorage {
    static func load(_ db: DirectDatabase, password: String, tableLimit: Int = 15) async throws -> PostgresStorage {
        guard db.kind == .postgres else { throw BackendError.unsupported("Storage details are only available for PostgreSQL.") }
        return try await PostgresDirect.withConnection(db, password: password) { conn in
            func rows(_ sql: String) async throws -> [PostgresRandomAccessRow] {
                do { return try await PostgresDirect.rows(conn, sql) }
                catch {
                    // the size functions take a lock on every table: one table held under an exclusive lock would otherwise freeze this screen until the 20 s timeout
                    if (error as? PSQLError)?.serverInfo?[.sqlState] == "55P03" {
                        throw BackendError.invalid("A table is locked right now (something holds an exclusive lock on it), so its size cannot be measured. Try again in a moment.")
                    }
                    throw error
                }
            }
            _ = try await PostgresDirect.rows(conn, "SET lock_timeout = '3s'")
            let name = try await rows("SELECT current_database() AS n").first.flatMap { try? $0["n"].decode(String.self) } ?? db.database
            let dbs = try await rows("SELECT datname AS n, pg_database_size(datname)::int8 AS b FROM pg_database WHERE datallowconn ORDER BY 2 DESC LIMIT 10")
                .compactMap { r -> PGSizedDatabase? in
                    guard let n = try? r["n"].decode(String.self), let b = try? r["b"].decode(Int64.self) else { return nil }
                    return PGSizedDatabase(name: n, bytes: b)
                }
            let tables = try await rows("""
            SELECT n.nspname AS s, c.relname AS t, pg_total_relation_size(c.oid)::int8 AS total, pg_relation_size(c.oid)::int8 AS heap,
                   pg_indexes_size(c.oid)::int8 AS idx, st.n_live_tup::int8 AS live, st.n_dead_tup::int8 AS dead,
                   greatest(st.last_vacuum, st.last_autovacuum) AS lv
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
              LEFT JOIN pg_stat_all_tables st ON st.relid = c.oid
             WHERE c.relkind IN ('r', 'm', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
             ORDER BY 3 DESC LIMIT \(tableLimit)
            """).compactMap { r -> PGSizedTable? in
                guard let s = try? r["s"].decode(String.self), let t = try? r["t"].decode(String.self), let total = try? r["total"].decode(Int64.self) else { return nil }
                return PGSizedTable(schema: s, table: t, totalBytes: total, tableBytes: (try? r["heap"].decode(Int64.self)) ?? 0,
                                    indexBytes: (try? r["idx"].decode(Int64.self)) ?? 0,
                                    live: (try? r["live"].decode(Int64?.self)) ?? nil, dead: (try? r["dead"].decode(Int64?.self)) ?? nil,
                                    lastVacuum: (try? r["lv"].decode(Date?.self)) ?? nil)
            }
            let unused = try await rows("""
            SELECT s.schemaname AS s, s.relname AS t, s.indexrelname AS i, pg_relation_size(s.indexrelid)::int8 AS b, s.idx_scan::int8 AS scans
              FROM pg_stat_user_indexes s JOIN pg_index x ON x.indexrelid = s.indexrelid
             WHERE s.idx_scan = 0 AND NOT x.indisunique AND NOT x.indisprimary AND pg_relation_size(s.indexrelid) >= 1048576
             ORDER BY 4 DESC LIMIT 15
            """).compactMap { r -> PGUnusedIndex? in
                guard let s = try? r["s"].decode(String.self), let t = try? r["t"].decode(String.self), let i = try? r["i"].decode(String.self),
                      let b = try? r["b"].decode(Int64.self) else { return nil }
                return PGUnusedIndex(schema: s, table: t, index: i, bytes: b, scans: (try? r["scans"].decode(Int64.self)) ?? 0)
            }
            let since = try? await rows("SELECT stats_reset AS r FROM pg_stat_database WHERE datname = current_database()").first.flatMap { try? $0["r"].decode(Date?.self) }
            return PostgresStorage(databaseName: name, databases: dbs, tables: tables, unusedIndexes: unused, statsSince: since ?? nil)
        }
    }
}
