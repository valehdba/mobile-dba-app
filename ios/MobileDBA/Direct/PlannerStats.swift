import Foundation
import PostgresNIO

// F66: are the planner's statistics fresh? The planner chooses plans from the statistics ANALYZE collects; a big table that was never analyzed, or whose rows
// changed a lot since the last analyze while autovacuum did not catch up (autovacuum off or blocked, a very large table, a bulk load), gets bad plans: a query
// that was fast turns slow overnight. Read-only: the statement that fixes it (ANALYZE, safe and online) is shown to copy; Maintenance can run it where allowed.

struct PGStaleTable: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let liveRows: Int64
    let modsSinceAnalyze: Int64
    let lastAnalyze: Date?              // the later of manual and automatic; nil: never
    var id: String { "\(schema).\(table)" }
    var neverAnalyzed: Bool { lastAnalyze == nil }
    var statement: String { "ANALYZE \(RoleAdmin.quoteIdent(schema)).\(RoleAdmin.quoteIdent(table));" }
}

enum PlannerStatsRules {
    static func findings(_ tables: [PGStaleTable], now: Date = Date()) -> [HealthIssue] {
        guard !tables.isEmpty else { return [] }
        var out: [HealthIssue] = []
        let never = tables.filter(\.neverAnalyzed).sorted { $0.liveRows > $1.liveRows }
        let stale = tables.filter { !$0.neverAnalyzed }.sorted { $0.modsSinceAnalyze > $1.modsSinceAnalyze }
        func names(_ l: [PGStaleTable]) -> String { l.prefix(3).map(\.id).joined(separator: ", ") + (l.count > 3 ? " and \(l.count - 3) more" : "") }
        if !never.isEmpty {
            out.append(HealthIssue(severity: .warning, text: "\(never.count == 1 ? "Table" : "\(never.count) tables") \(names(never)) \(never.count == 1 ? "has" : "have") never been analyzed (about \(compactCount(never[0].liveRows)) rows in the biggest): the planner is guessing. Run ANALYZE, and find out why autovacuum has not."))
        }
        if let worst = stale.first {
            let ago = worst.lastAnalyze.map { OracleHealth.duration(now.timeIntervalSince($0)) } ?? "?"
            out.append(HealthIssue(severity: .warning, text: "\(stale.count == 1 ? "Table" : "\(stale.count) tables") \(names(stale)) changed a lot since the last analyze (\(worst.id): \(compactCount(worst.modsSinceAnalyze)) rows changed of about \(compactCount(worst.liveRows)), last analyzed \(ago) ago): plans may be built on old statistics."))
        }
        return out
    }
}

extension PostgresDirect {
    /// Tables of 10,000 live rows or more that were never analyzed, or whose changes since the last analyze are at least 20 % of the rows (and 10,000) and whose last
    /// analyze is older than `staleHours` (autovacuum would normally have caught up within minutes).
    static func staleStatisticsSQL(staleHours: Int) -> String {
        """
        SELECT schemaname::text AS s, relname::text AS t, n_live_tup::int8 AS live, n_mod_since_analyze::int8 AS mods, greatest(last_analyze, last_autoanalyze) AS la
          FROM pg_stat_user_tables
         WHERE n_live_tup >= 10000
           AND (greatest(last_analyze, last_autoanalyze) IS NULL
                OR (n_mod_since_analyze >= greatest(10000, n_live_tup * 0.2) AND greatest(last_analyze, last_autoanalyze) < now() - interval '\(max(0, staleHours)) hours'))
         ORDER BY n_mod_since_analyze DESC, n_live_tup DESC LIMIT 50
        """
    }

    static func staleStatistics(_ db: DirectDatabase, password: String, staleHours: Int = 24) async throws -> [PGStaleTable] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, staleStatisticsSQL(staleHours: staleHours)).compactMap { r in
                guard let s = try? r["s"].decode(String.self), let t = try? r["t"].decode(String.self) else { return nil }
                return PGStaleTable(schema: s, table: t, liveRows: (try? r["live"].decode(Int64.self)) ?? 0, modsSinceAnalyze: (try? r["mods"].decode(Int64.self)) ?? 0, lastAnalyze: (try? r["la"].decode(Date?.self)) ?? nil)
            }
        }
    }
}
