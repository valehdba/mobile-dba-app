import Foundation
import PostgresNIO

// F37: is autovacuum keeping up, and how close are the transaction IDs to wraparound? PostgreSQL only. Read-only.
//
// What it shows: the autovacuum workers running now (and which of them are the emergency kind, "to prevent wraparound"), the tables with the oldest
// transaction IDs, the tables whose dead rows are well past what autovacuum should already have cleaned, and, from the history the app keeps, how fast the
// transaction ID age grows and when it would reach the wraparound limit. The sizes are not read (the size functions lock the table): none is needed.

struct AutovacuumWorker: Identifiable, Equatable, Sendable {
    let pid: Int
    let database: String?
    let operation: String            // "VACUUM", "VACUUM ANALYZE", "ANALYZE"
    let table: String?               // schema.table as the worker reports it
    let toPreventWraparound: Bool    // the emergency kind: it cannot be cancelled by a lock request and it is not optional
    let runningSeconds: Double?
    var id: Int { pid }
}

struct TableXID: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let isToast: Bool
    let xidAge: Int64
    let multixactAge: Int64
    var id: String { "\(schema).\(table)\(isToast ? "#toast" : "")" }
    var display: String { isToast ? "\(schema).\(table) (toast)" : "\(schema).\(table)" }
}

struct AutovacuumBehind: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let deadTuples: Int64
    let liveEstimate: Double
    let threshold: Double            // dead rows at which autovacuum should start: threshold + scale factor x rows
    let lastAutovacuum: Date?
    let lastVacuum: Date?
    let autovacuumDisabled: Bool     // switched off for this table (autovacuum_enabled = false)
    var id: String { "\(schema).\(table)" }
    var ratio: Double { threshold > 0 ? Double(deadTuples) / threshold : 0 }
}

struct AutovacuumSettings: Equatable, Sendable {
    var enabled = true
    var maxWorkers = 3
    var naptimeSeconds = 60
    var freezeMaxAge: Int64 = 200_000_000
    var costDelayMs: Double = 2
    var costLimit = -1
}

struct AutovacuumReport: Equatable, Sendable {
    let settings: AutovacuumSettings
    let workers: [AutovacuumWorker]
    let oldest: [TableXID]
    let behind: [AutovacuumBehind]
    let databaseXidAge: Int64?
    let now: Date
}

struct AutovacuumFinding: Identifiable, Equatable {
    let severity: Severity
    let text: String
    var id: String { text }
}

enum XIDForecast {
    /// Transaction IDs are 32 bits and wrap at about 2.1 billion; the server stops accepting writes a little before.
    static let wraparoundLimit: Int64 = 2_100_000_000
    static let flatPerDay: Double = 10_000
    static let suddenMin: Double = 50_000_000

    static func millions(_ n: Double) -> String { String(format: "%.0f", n / 1_000_000) }

    /// "1,600 million" for a big age, the plain number for a small one (a young table is not "0 million").
    static func age(_ n: Int64) -> String { n >= 1_000_000 ? "\(millions(Double(n))) million" : n.formatted() }
    static func ageShort(_ n: Int64) -> String { n >= 1_000_000 ? "\(millions(Double(n))) M" : n.formatted() }

    /// "Uses about 12 million transaction IDs a day; at that pace the wraparound limit is reached in about 160 days."
    static func sentence(_ f: SpaceForecast) -> String? {
        switch f.state {
        case .notEnough: return nil
        case .notGrowing: return "The transaction ID age is not growing."
        case .overCapacity: return "The transaction ID age is already past the wraparound limit."
        case .growing:
            var s = "Uses about \(millions(f.perDay)) million transaction IDs a day"
            if let left = f.daysLeft { s += "; at that pace the age reaches the 2,100 million wraparound limit in about \(SpaceForecast.days(left))" }
            return s + ". (Vacuum lowers it again; this is the pace if it were not.)"
        }
    }

    /// For the status dot and the alerts: the limits of "days left" are the same as for the disk forecast.
    static func issues(_ f: SpaceForecast, limits: AlertLimits) -> [HealthIssue] {
        let l = limits.clamped
        guard f.state == .growing, let left = f.daysLeft, left < Double(l.forecastWarnDays) else { return [] }
        let text = "Transaction IDs are used at about \(millions(f.perDay)) million a day: at that pace the age reaches the wraparound limit in about \(SpaceForecast.days(left)), and the database then stops accepting writes."
        return [HealthIssue(severity: left < Double(l.forecastCriticalDays) ? .critical : .warning, text: text)]
    }
}

enum Autovacuum {
    /// A table a worker is vacuuming right now is not "behind": it is being dealt with.
    static func excludingWorkedOn(_ behind: [AutovacuumBehind], workers: [AutovacuumWorker]) -> [AutovacuumBehind] {
        let active = Set(workers.compactMap { $0.table?.replacingOccurrences(of: "\"", with: "") })
        return behind.filter { !active.contains("\($0.schema).\($0.table)") }
    }

    /// "autovacuum: VACUUM ANALYZE public.orders (to prevent wraparound)" -> operation, table, emergency?
    static func parse(query: String) -> (operation: String, table: String?, wraparound: Bool)? {
        let prefix = "autovacuum: "
        guard query.hasPrefix(prefix) else { return nil }
        var rest = String(query.dropFirst(prefix.count))
        let wrap = rest.hasSuffix("(to prevent wraparound)")
        if wrap { rest = String(rest.dropLast("(to prevent wraparound)".count)).trimmingCharacters(in: .whitespaces) }
        for op in ["VACUUM ANALYZE", "VACUUM", "ANALYZE"] where rest.hasPrefix(op + " ") {
            let table = rest.dropFirst(op.count + 1).trimmingCharacters(in: .whitespaces)
            return (op, table.isEmpty ? nil : table, wrap)
        }
        return (rest, nil, wrap)
    }

    /// What deserves a sentence, worst first.
    static func findings(_ r: AutovacuumReport, limits: AlertLimits = .standard) -> [AutovacuumFinding] {
        var out: [AutovacuumFinding] = []
        let l = limits.clamped
        if !r.settings.enabled {
            out.append(AutovacuumFinding(severity: .critical, text: "Autovacuum is switched off for the whole server: dead rows and old transaction IDs are no longer cleaned up on their own."))
        }
        let warnAge = Int64(l.xidWarnMillions) * 1_000_000, critAge = Int64(l.xidCriticalMillions) * 1_000_000
        if let worst = r.oldest.first {
            let pct = Int((Double(worst.xidAge) / Double(XIDForecast.wraparoundLimit) * 100).rounded())
            let running = r.workers.contains { $0.toPreventWraparound && ($0.table ?? "").hasSuffix(worst.table) }
            if worst.xidAge >= critAge {
                out.append(AutovacuumFinding(severity: .critical, text: "\(worst.display) has transaction IDs \(XIDForecast.age(worst.xidAge)) old (\(pct) % of the way to wraparound)." + (running ? " An emergency autovacuum is working on it now." : " Vacuum it now (VACUUM FREEZE) and find out what keeps autovacuum from freezing it.")))
            } else if worst.xidAge >= warnAge {
                out.append(AutovacuumFinding(severity: .warning, text: "\(worst.display) has transaction IDs \(XIDForecast.age(worst.xidAge)) old (\(pct) % of the way to wraparound)." + (running ? " An emergency autovacuum is working on it." : "")))
            } else if worst.xidAge >= r.settings.freezeMaxAge, !running {
                out.append(AutovacuumFinding(severity: .warning, text: "\(worst.display) is past autovacuum_freeze_max_age (\(XIDForecast.millions(Double(r.settings.freezeMaxAge))) million) and no emergency autovacuum is working on it: something is keeping it from starting."))
            }
        }
        let emergency = r.workers.filter(\.toPreventWraparound)
        if !emergency.isEmpty {
            out.append(AutovacuumFinding(severity: .warning, text: "\(emergency.count) autovacuum worker\(emergency.count == 1 ? " is" : "s are") running to prevent wraparound (\(emergency.compactMap(\.table).prefix(2).joined(separator: ", "))). These are not optional and are not stopped by other sessions' locks; expect extra load until they finish."))
        }
        if r.workers.count >= r.settings.maxWorkers, r.settings.maxWorkers > 0, !r.behind.isEmpty {
            out.append(AutovacuumFinding(severity: .warning, text: "All \(r.settings.maxWorkers) autovacuum workers are busy while \(r.behind.count) table\(r.behind.count == 1 ? " is" : "s are") waiting: raise autovacuum_max_workers or the cost limit, or vacuum the biggest one by hand."))
        }
        for b in r.behind.prefix(3) {
            let ago = b.lastAutovacuum.map { "last autovacuum \(OracleHealth.duration(r.now.timeIntervalSince($0))) ago" } ?? "never autovacuumed"
            let why = b.autovacuumDisabled ? "autovacuum is switched off for this table" : "autovacuum is not keeping up (busy workers, a low cost limit, or an old transaction or replication slot holding back cleanup)"
            out.append(AutovacuumFinding(severity: .warning,
                                         text: "\(b.id) has \(b.deadTuples.formatted()) dead rows, \(String(format: "%.1f", b.ratio)) times the point where autovacuum starts; \(ago); \(why)."))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

// MARK: - Queries

extension PostgresDirect {
    static let autovacuumSettingsSQL = """
    SELECT name::text AS name, setting::text AS setting FROM pg_settings
     WHERE name IN ('autovacuum', 'autovacuum_max_workers', 'autovacuum_naptime', 'autovacuum_freeze_max_age', 'autovacuum_vacuum_cost_delay', 'autovacuum_vacuum_cost_limit')
    """

    static let autovacuumWorkersSQL = """
    SELECT a.pid::int AS pid, a.datname::text AS datname, a.query::text AS query, EXTRACT(EPOCH FROM now() - a.xact_start)::float8 AS secs
      FROM pg_stat_activity a WHERE a.backend_type = 'autovacuum worker' ORDER BY a.xact_start NULLS LAST
    """

    /// Oldest first. A TOAST table is shown under the table it belongs to.
    static let oldestXidSQL = """
    SELECT coalesce(o_n.nspname, n.nspname)::text AS schema, coalesce(o.relname, c.relname)::text AS tbl, (c.relkind = 't') AS toast,
           age(c.relfrozenxid)::int8 AS xid_age, mxid_age(c.relminmxid)::int8 AS mxid_age
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_class o ON o.reltoastrelid = c.oid AND c.relkind = 't' LEFT JOIN pg_namespace o_n ON o_n.oid = o.relnamespace
     WHERE c.relkind IN ('r', 'm', 't') AND c.relfrozenxid <> 0 AND n.nspname NOT IN ('information_schema')
       AND coalesce(o_n.nspname, n.nspname) NOT IN ('pg_catalog', 'information_schema')
     ORDER BY age(c.relfrozenxid) DESC LIMIT 15
    """

    /// Tables whose dead rows are past the point where autovacuum starts (its threshold plus scale factor times the rows, with the table's own options).
    static let behindSQL = """
    SELECT n.nspname::text AS schema, c.relname::text AS tbl, s.n_dead_tup::int8 AS dead, c.reltuples::float8 AS live, s.last_autovacuum AS last_av, s.last_vacuum AS last_v,
           (SELECT lower(split_part(o, '=', 2)) = 'false' FROM unnest(c.reloptions) o WHERE o LIKE 'autovacuum_enabled=%') AS disabled,
           coalesce((SELECT split_part(o, '=', 2)::float8 FROM unnest(c.reloptions) o WHERE o LIKE 'autovacuum_vacuum_threshold=%'), current_setting('autovacuum_vacuum_threshold')::float8)
         + coalesce((SELECT split_part(o, '=', 2)::float8 FROM unnest(c.reloptions) o WHERE o LIKE 'autovacuum_vacuum_scale_factor=%'), current_setting('autovacuum_vacuum_scale_factor')::float8)
           * greatest(c.reltuples, 0) AS threshold
      FROM pg_stat_all_tables s JOIN pg_class c ON c.oid = s.relid JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY s.n_dead_tup DESC LIMIT 200
    """

    static func autovacuumReport(_ db: DirectDatabase, password: String) async throws -> AutovacuumReport {
        try await withConnection(db, password: password) { conn in
            var st = AutovacuumSettings()
            for r in try await rows(conn, autovacuumSettingsSQL) {
                guard let n = try? r["name"].decode(String.self), let v = try? r["setting"].decode(String.self) else { continue }
                switch n {
                case "autovacuum": st.enabled = v == "on"
                case "autovacuum_max_workers": st.maxWorkers = Int(v) ?? st.maxWorkers
                case "autovacuum_naptime": st.naptimeSeconds = Int(v) ?? st.naptimeSeconds
                case "autovacuum_freeze_max_age": st.freezeMaxAge = Int64(v) ?? st.freezeMaxAge
                case "autovacuum_vacuum_cost_delay": st.costDelayMs = Double(v) ?? st.costDelayMs
                case "autovacuum_vacuum_cost_limit": st.costLimit = Int(v) ?? st.costLimit
                default: break
                }
            }
            let workers: [AutovacuumWorker] = ((try? await rows(conn, autovacuumWorkersSQL)) ?? []).compactMap { r in
                guard let pid = try? r["pid"].decode(Int.self), let q = (try? r["query"].decode(String?.self)) ?? nil, let p = Autovacuum.parse(query: q) else { return nil }
                return AutovacuumWorker(pid: pid, database: (try? r["datname"].decode(String?.self)) ?? nil, operation: p.operation, table: p.table, toPreventWraparound: p.wraparound,
                                        runningSeconds: (try? r["secs"].decode(Double?.self)) ?? nil)
            }
            let oldest: [TableXID] = try await rows(conn, oldestXidSQL).compactMap { r in
                guard let s = try? r["schema"].decode(String.self), let t = try? r["tbl"].decode(String.self), let a = try? r["xid_age"].decode(Int64.self) else { return nil }
                return TableXID(schema: s, table: t, isToast: (try? r["toast"].decode(Bool.self)) ?? false, xidAge: a, multixactAge: (try? r["mxid_age"].decode(Int64.self)) ?? 0)
            }
            let behind: [AutovacuumBehind] = ((try? await rows(conn, behindSQL)) ?? []).compactMap { r in
                guard let s = try? r["schema"].decode(String.self), let t = try? r["tbl"].decode(String.self), let dead = (try? r["dead"].decode(Int64?.self)) ?? nil,
                      let threshold = (try? r["threshold"].decode(Double?.self)) ?? nil else { return nil }
                let disabled = ((try? r["disabled"].decode(Bool?.self)) ?? nil) ?? false
                guard Double(dead) > threshold, dead >= 1_000 else { return nil }
                let row = AutovacuumBehind(schema: s, table: t, deadTuples: dead, liveEstimate: (try? r["live"].decode(Double.self)) ?? 0, threshold: threshold,
                                           lastAutovacuum: (try? r["last_av"].decode(Date?.self)) ?? nil, lastVacuum: (try? r["last_v"].decode(Date?.self)) ?? nil, autovacuumDisabled: disabled)
                // well past the point (twice), or never cleaned although it is past it: not just "about to be picked up"
                return (row.ratio >= 2 || disabled || row.lastAutovacuum == nil) ? row : nil
            }.sorted { $0.deadTuples > $1.deadTuples }.prefix(10).map { $0 }
            let dbAge = (try? await rows(conn, "SELECT max(age(datfrozenxid))::int8 AS age FROM pg_database WHERE datallowconn").first?["age"].decode(Int64.self)) ?? nil
            return AutovacuumReport(settings: st, workers: workers, oldest: oldest, behind: Autovacuum.excludingWorkedOn(behind, workers: workers), databaseXidAge: dbAge, now: Date())
        }
    }
}
