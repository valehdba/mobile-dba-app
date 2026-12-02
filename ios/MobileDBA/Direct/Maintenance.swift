import Foundation
import PostgresNIO

// F36: maintenance on one table of a PostgreSQL database: VACUUM, VACUUM + ANALYZE, ANALYZE, and REINDEX TABLE CONCURRENTLY.
//
// Unlike a change to users, these CANNOT run inside a transaction (PostgreSQL refuses VACUUM and REINDEX CONCURRENTLY in one), so there is no "all or
// nothing" and no rollback-based dry run. What replaces them:
//  * a CHECK first, which changes nothing: the table exists, may be maintained by this user, how big it is, how many dead rows;
//  * only these four statements, built from a table that was READ from the server (so the name is real) and quoted in one place;
//  * not offered at all: VACUUM FULL and CLUSTER (they lock the table against reads and writes), REINDEX without CONCURRENTLY, anything on a whole
//    database or on the system catalogs;
//  * a short lock timeout (5 s): if the table is locked the statement fails at once instead of queuing behind it and blocking everyone behind IT;
//  * a user who does not own the table is refused up front, because PostgreSQL would only print a warning and do nothing, and "Done" would be a lie;
//  * afterwards the result is READ BACK (the table's last vacuum or analyze time, or that every index file was really rebuilt), so "Done" means it
//    happened, and "finished but not visible yet" is said as such.

struct PGTableInfo: Identifiable, Equatable, Sendable {
    let schema: String
    let name: String
    let kind: String                 // r table, m materialized view
    let totalBytes: Int64
    let heapBytes: Int64
    let indexBytes: Int64
    let indexCount: Int
    let indexFiles: [Int64]          // the files of the indexes: all different after a REINDEX
    let liveTuples: Int64?
    let deadTuples: Int64?
    let lastVacuum: Date?
    let lastAutovacuum: Date?
    let lastAnalyze: Date?
    let lastAutoanalyze: Date?
    let modsSinceAnalyze: Int64?
    let owner: String
    let canMaintain: Bool            // the user is the owner, a member of the owner role, or a superuser
    var sizesApproximate = false     // a table was locked while the list was read, so sizes come from the catalog's page counts (the last vacuum or analyze)

    var id: String { "\(schema).\(name)" }
    var qualified: String { "\(RoleAdmin.quoteIdent(schema)).\(RoleAdmin.quoteIdent(name))" }

    var deadFraction: Double {
        guard let live = liveTuples, let dead = deadTuples, live + dead > 0 else { return 0 }
        return Double(dead) / Double(live + dead)
    }
    var lastVacuumed: Date? { [lastVacuum, lastAutovacuum].compactMap { $0 }.max() }
    var lastAnalyzed: Date? { [lastAnalyze, lastAutoanalyze].compactMap { $0 }.max() }

    /// Worth a vacuum: enough dead rows to matter, and a real share of the table.
    var needsVacuum: Bool { (deadTuples ?? 0) >= 1_000 && deadFraction >= 0.10 }
    /// Worth an analyze: a tenth of the rows changed since the statistics were taken.
    var needsAnalyze: Bool {
        guard let mods = modsSinceAnalyze, mods >= 1_000 else { return false }
        return Double(mods) >= 0.10 * Double(max(1, liveTuples ?? 0))
    }
}

enum MaintenanceAction: String, CaseIterable, Identifiable, Sendable {
    case vacuum = "VACUUM", vacuumAnalyze = "VACUUM + ANALYZE", analyze = "ANALYZE", reindex = "REINDEX (concurrently)"
    var id: String { rawValue }

    var symbol: String { switch self { case .vacuum: return "trash.slash"; case .vacuumAnalyze: return "sparkles"; case .analyze: return "chart.bar.doc.horizontal"; case .reindex: return "arrow.triangle.2.circlepath" } }

    var explanation: String {
        switch self {
        case .vacuum: return "Makes the space of dead rows reusable and updates what vacuum keeps (the visibility map, old transaction IDs). Reads and writes carry on. The file does not get smaller."
        case .vacuumAnalyze: return "A vacuum, then fresh statistics for the planner, in one statement. Reads and writes carry on."
        case .analyze: return "Reads a sample of the table and updates the statistics the planner uses to choose plans. Light; reads and writes carry on."
        case .reindex: return "Rebuilds every index of the table without blocking writes: a new copy of each index is built beside the old one, then swapped in. Needs room for a copy of each index and takes longer than the others."
        }
    }

    func statement(_ t: PGTableInfo) -> String {
        switch self {
        case .vacuum: return "VACUUM \(t.qualified)"
        case .vacuumAnalyze: return "VACUUM (ANALYZE) \(t.qualified)"
        case .analyze: return "ANALYZE \(t.qualified)"
        case .reindex: return "REINDEX TABLE CONCURRENTLY \(t.qualified)"
        }
    }
}

struct MaintenancePlan: Equatable, Sendable {
    let action: MaintenanceAction
    let table: PGTableInfo
    let statement: String
    let warnings: [String]
    var confirmWord: String { table.name }
    var title: String { "\(action.rawValue) \(table.id)" }
}

struct MaintenanceCheck: Equatable, Sendable {
    let table: PGTableInfo
    let problem: String?             // nil: it can be run
}

struct MaintenanceOutcome: Equatable, Sendable {
    let statement: String
    let seconds: Double
    let before: PGTableInfo
    let after: PGTableInfo?
    let verified: Bool
    let message: String
}

enum Maintenance {
    enum Refusal: Error, Equatable { case why(String) }

    /// The statement for an action on a table that was read from the server, or the reason it cannot be offered.
    static func plan(_ action: MaintenanceAction, table: PGTableInfo?) -> Result<MaintenancePlan, Refusal> {
        guard let t = table else { return .failure(.why("That table was not found. It may have been dropped or renamed.")) }
        guard t.kind == "r" || t.kind == "m" else { return .failure(.why("Only tables and materialized views are maintained from here. (A partitioned table is maintained through its partitions.)")) }
        guard t.canMaintain else { return .failure(.why("\(t.id) belongs to \(t.owner), and this user is not that role or a member of it. PostgreSQL would only print a warning and do nothing, so it is not offered.")) }
        if action == .reindex, t.indexCount == 0 { return .failure(.why("\(t.id) has no indexes to rebuild.")) }
        var warnings: [String] = []
        switch action {
        case .reindex:
            warnings.append("Needs about \(formatBytes(t.indexBytes)) of free disk space for the new copies of its indexes, and takes longer than a vacuum.")
            warnings.append("If it fails or is cancelled it leaves an invalid index behind: it shows on the Risks screen and has to be dropped and built again.")
            warnings.append("It waits for transactions that are open now to finish before it can swap the indexes in.")
        case .vacuum, .vacuumAnalyze:
            if t.heapBytes >= 10 * 1_073_741_824 { warnings.append("This table is \(formatBytes(t.heapBytes)): a vacuum can take a long time and reads a lot of it, which adds load.") }
        case .analyze: break
        }
        if t.kind == "m", action == .vacuum || action == .vacuumAnalyze { warnings.append("This is a materialized view: its dead rows come from refreshes.") }
        return .success(MaintenancePlan(action: action, table: t, statement: action.statement(t), warnings: warnings))
    }

    /// The sentence for the check that changes nothing.
    static func checkProblem(_ t: PGTableInfo?, action: MaintenanceAction) -> String? {
        if case let .failure(.why(w)) = plan(action, table: t) { return w }
        return nil
    }

    /// Did it really happen? Read back from the table afterwards.
    static func verified(_ action: MaintenanceAction, before: PGTableInfo, after: PGTableInfo) -> Bool {
        func newer(_ a: Date?, than b: Date?) -> Bool { guard let a else { return false }; return b.map { a > $0 } ?? true }
        let vac = newer(after.lastVacuum, than: before.lastVacuum), ana = newer(after.lastAnalyze, than: before.lastAnalyze)
        switch action {
        case .vacuum: return vac
        case .analyze: return ana
        case .vacuumAnalyze: return vac && ana
        case .reindex: return !after.indexFiles.isEmpty && Set(after.indexFiles).isDisjoint(with: Set(before.indexFiles))
        }
    }

    /// What changed, in words.
    static func summary(_ action: MaintenanceAction, before: PGTableInfo, after: PGTableInfo, seconds: Double) -> String {
        var parts = ["Took \(String(format: "%.1f", seconds)) s."]
        if action != .analyze && action != .reindex, let b = before.deadTuples, let a = after.deadTuples { parts.append("Dead rows: \(b.formatted()) before, \(a.formatted()) now.") }
        if action == .reindex { parts.append("Indexes: \(formatBytes(before.indexBytes)) before, \(formatBytes(after.indexBytes)) now.") }
        if action == .vacuum || action == .vacuumAnalyze, before.heapBytes != after.heapBytes { parts.append("Table file: \(formatBytes(before.heapBytes)) before, \(formatBytes(after.heapBytes)) now.") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Queries

extension PostgresDirect {
    /// The sizes the exact way (the size functions take a lock on every table, so ONE table held under an exclusive lock would stop the whole list), or from
    /// the catalog's page counts, which take no lock and are only as fresh as the last vacuum or analyze.
    static func tablesBaseSQL(exact: Bool) -> String {
        let sizes = exact
            ? "pg_total_relation_size(c.oid)::int8 AS total, pg_relation_size(c.oid)::int8 AS heap, pg_indexes_size(c.oid)::int8 AS idx,"
            : """
              ((c.relpages::int8 + coalesce((SELECT sum(ic.relpages) FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = c.oid), 0)::int8) * current_setting('block_size')::int8) AS total,
              (c.relpages::int8 * current_setting('block_size')::int8) AS heap,
              (coalesce((SELECT sum(ic.relpages) FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = c.oid), 0)::int8 * current_setting('block_size')::int8) AS idx,
              """
        return baseHead + sizes + baseTail
    }

    private static let baseHead = """
    SELECT n.nspname::text AS schema, c.relname::text AS name, c.relkind::text AS kind,

    """

    private static let baseTail = """

           (SELECT count(*) FROM pg_index i WHERE i.indrelid = c.oid)::int AS idx_count,
           ARRAY(SELECT ic.relfilenode::int8 FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = c.oid ORDER BY ic.oid) AS idx_files,
           s.n_live_tup::int8 AS live, s.n_dead_tup::int8 AS dead, s.last_vacuum AS last_vacuum, s.last_autovacuum AS last_autovacuum,
           s.last_analyze AS last_analyze, s.last_autoanalyze AS last_autoanalyze, s.n_mod_since_analyze::int8 AS mods,
           pg_get_userbyid(c.relowner)::text AS owner, pg_has_role(current_user, c.relowner, 'USAGE') AS can_maintain
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
     WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_toast%'
    """

    /// Reads with the exact sizes, and with the estimates when a table is locked (lock_not_available).
    private static func readTables(_ conn: PostgresConnection, filter: String, order: String) async throws -> [PGTableInfo] {
        _ = try await rows(conn, "SET lock_timeout = '1500ms'")
        do {
            return try await rows(conn, tablesBaseSQL(exact: true) + filter + order).compactMap(tableInfo)
        } catch {
            guard (error as? PSQLError)?.serverInfo?[.sqlState] == "55P03" else { throw error }
            var list = try await rows(conn, tablesBaseSQL(exact: false) + filter + order).compactMap(tableInfo)
            for i in list.indices { list[i].sizesApproximate = true }
            return list
        }
    }

    static func tableInfo(_ r: PostgresRandomAccessRow) -> PGTableInfo? {
        guard let schema = try? r["schema"].decode(String.self), let name = try? r["name"].decode(String.self) else { return nil }
        func i64(_ k: String) -> Int64? { (try? r[k].decode(Int64?.self)) ?? nil }
        func date(_ k: String) -> Date? { (try? r[k].decode(Date?.self)) ?? nil }
        return PGTableInfo(schema: schema, name: name, kind: (try? r["kind"].decode(String.self)) ?? "r", totalBytes: i64("total") ?? 0, heapBytes: i64("heap") ?? 0,
                           indexBytes: i64("idx") ?? 0, indexCount: (try? r["idx_count"].decode(Int.self)) ?? 0, indexFiles: (try? r["idx_files"].decode([Int64].self)) ?? [],
                           liveTuples: i64("live"), deadTuples: i64("dead"), lastVacuum: date("last_vacuum"), lastAutovacuum: date("last_autovacuum"),
                           lastAnalyze: date("last_analyze"), lastAutoanalyze: date("last_autoanalyze"), modsSinceAnalyze: i64("mods"),
                           owner: (try? r["owner"].decode(String.self)) ?? "?", canMaintain: (try? r["can_maintain"].decode(Bool.self)) ?? false)
    }

    static func maintenanceTables(_ db: DirectDatabase, password: String) async throws -> [PGTableInfo] {
        try await withConnection(db, password: password) { conn in
            try await readTables(conn, filter: "", order: " ORDER BY s.n_dead_tup DESC NULLS LAST, 4 DESC LIMIT 300")
        }
    }

    static func readTable(_ conn: PostgresConnection, schema: String, name: String) async throws -> PGTableInfo? {
        try await readTables(conn, filter: " AND n.nspname = \(RoleAdmin.quoteLiteral(schema)) AND c.relname = \(RoleAdmin.quoteLiteral(name))", order: "").first
    }

    /// The check that changes nothing: the table as it is now, and whether this action can be offered for it.
    static func maintenanceCheck(_ db: DirectDatabase, password: String, schema: String, name: String) async throws -> PGTableInfo? {
        try await withConnection(db, password: password) { try await readTable($0, schema: schema, name: name) }
    }

    /// Runs the statement of a plan on its own connection (no transaction, no statement timeout, a short lock timeout) and reads the result back.
    static func runMaintenance(_ db: DirectDatabase, password: String, plan: MaintenancePlan) async throws -> MaintenanceOutcome {
        try await withConnection(db, password: password) { conn in
            guard let before = try await readTable(conn, schema: plan.table.schema, name: plan.table.name) else {
                throw BackendError.invalid("That table was not found any more. Nothing was run.")
            }
            if case let .failure(.why(w)) = Maintenance.plan(plan.action, table: before) { throw BackendError.invalid(w + " Nothing was run.") }
            _ = try await rows(conn, "SET statement_timeout = 0")
            _ = try await rows(conn, "SET lock_timeout = '5s'")
            let started = Date()
            do { _ = try await rows(conn, plan.statement) }
            catch {
                // lock_not_available after the 5 second timeout: something holds a lock, or (REINDEX CONCURRENTLY) a transaction that was open when it started is still open
                let hint = (error as? PSQLError)?.serverInfo?[.sqlState] == "55P03"
                    ? "\n\nSomething held a lock for more than 5 seconds" + (plan.action == .reindex ? ", or a transaction that was open when this started has not finished (REINDEX CONCURRENTLY waits for those)" : "") + ". Nothing was changed. Look for a long transaction on the Connections screen and try again."
                    : ""
                throw BackendError.invalid("\(DirectErrors.describe(error))\(hint)\n\nFailed: \(plan.statement)")
            }
            let seconds = Date().timeIntervalSince(started)
            var after: PGTableInfo?
            var ok = false
            for _ in 0 ..< 6 {                                   // the statistics can lag a moment behind
                after = try await readTable(conn, schema: plan.table.schema, name: plan.table.name)
                if let a = after, Maintenance.verified(plan.action, before: before, after: a) { ok = true; break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let a = after else { return MaintenanceOutcome(statement: plan.statement, seconds: seconds, before: before, after: nil, verified: false, message: "It ran, but the table could not be read afterwards.") }
            let words = Maintenance.summary(plan.action, before: before, after: a, seconds: seconds)
            return MaintenanceOutcome(statement: plan.statement, seconds: seconds, before: before, after: a, verified: ok,
                                      message: ok ? "Done. \(words)" : "It ran without an error, but the table does not show the result yet. \(words)")
        }
    }
}
