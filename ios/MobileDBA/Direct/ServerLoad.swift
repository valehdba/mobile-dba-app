import Foundation
import OracleNIO
import PostgresNIO

// F85: how loaded the database server is right now: CPU, I/O, sessions and the work being done, refreshed every few seconds while the screen is open.
// Both engines keep cumulative counters (v$sysstat, v$osstat, v$sys_time_model for Oracle; pg_stat_database and pg_stat_wal for PostgreSQL), so a rate is the difference
// between two readings divided by the time between them. (Oracle's v$sysmetric would give rates at once, but it is empty inside a pluggable database.) PostgreSQL cannot see the host's CPU without SSH: "sessions on CPU" is what it can say (Tools > Server resources has the host's load over SSH).
// Read-only, one cheap query per reading.

enum LoadGroup: String, CaseIterable, Sendable { case cpu = "CPU", io = "I/O", sessions = "Sessions", work = "Work" }

enum LoadUnit: Sendable {
    case percent, perSecond, bytesPerSecond, count, milliseconds, cores, load
    func format(_ v: Double) -> String {
        switch self {
        case .percent: return String(format: v < 10 ? "%.1f %%" : "%.0f %%", v)
        case .perSecond: return v >= 1000 ? String(format: "%.1fK /s", v / 1000) : String(format: v < 10 ? "%.1f /s" : "%.0f /s", v)
        case .bytesPerSecond: return formatBytes(Int64(max(0, v))) + "/s"
        case .count: return String(format: "%.0f", v)
        case .milliseconds: return String(format: v < 10 ? "%.1f ms" : "%.0f ms", v)
        case .cores: return String(format: "%.2f", v)
        case .load: return String(format: "%.2f", v)
        }
    }
}

struct LoadMetric: Identifiable, Equatable, Sendable {
    let id: String
    let group: LoadGroup
    let title: String
    let value: Double
    let unit: LoadUnit
    var text: String { unit.format(value) }
    static func == (a: LoadMetric, b: LoadMetric) -> Bool { a.id == b.id && a.value == b.value }
}

/// What one query returned. `counters` only ever grow; `gauges` are "now" values (session counts, load average, settings).
struct LoadReading: Equatable, Sendable {
    var time: Date
    var kind: DBKind
    var counters: [String: Double] = [:]
    var gauges: [String: Double] = [:]
    var cores: Int?
    var notes: [String] = []
}

struct LoadSnapshot: Equatable, Sendable {
    var metrics: [LoadMetric]
    var cores: Int?
    var notes: [String]
    var measuring: Bool                  // PostgreSQL's first reading: no rate yet
    func metric(_ id: String) -> LoadMetric? { metrics.first { $0.id == id } }
}

enum ServerLoad {
    // MARK: turning readings into metrics (pure)

    /// `prev` is the reading before this one (nil on the first). A counter that went down (statistics reset, restart) gives no rate for that step.
    static func snapshot(_ now: LoadReading, previous prev: LoadReading?) -> LoadSnapshot {
        now.kind == .oracle ? oracle(now, previous: prev) : postgres(now, previous: prev)
    }

    static func rate(_ key: String, _ now: LoadReading, _ prev: LoadReading?) -> Double? {
        guard let prev, let a = prev.counters[key], let b = now.counters[key] else { return nil }
        let dt = now.time.timeIntervalSince(prev.time)
        guard dt >= 0.5, b >= a else { return nil }
        return (b - a) / dt
    }

    static func postgres(_ now: LoadReading, previous prev: LoadReading?) -> LoadSnapshot {
        var m: [LoadMetric] = []
        func add(_ id: String, _ g: LoadGroup, _ title: String, _ v: Double?, _ u: LoadUnit) { if let v { m.append(LoadMetric(id: id, group: g, title: title, value: v, unit: u)) } }
        let g = now.gauges
        let block = g["block_size"] ?? 8192
        add("cpuSessions", .cpu, "Sessions on CPU", g["on_cpu"], .count)
        add("active", .sessions, "Active sessions", g["active"], .count)
        add("waitIO", .sessions, "Waiting on I/O", g["wait_io"], .count)
        add("waitLock", .sessions, "Waiting on locks", g["wait_lock"], .count)
        add("waitOther", .sessions, "Waiting on other", g["wait_other"], .count)
        add("idleXact", .sessions, "Idle in transaction", g["idle_xact"], .count)
        if let total = g["connections"], let max = g["max_connections"], max > 0 { add("connUse", .sessions, "Connections used", min(100, total / max * 100), .percent) }

        let measuring = prev == nil
        let read = rate("blks_read", now, prev), hit = rate("blks_hit", now, prev)
        add("diskReads", .io, "Disk reads", read.map { $0 * block }, .bytesPerSecond)
        if let read, let hit, read + hit > 0 { add("cacheHit", .io, "Cache hit", hit / (read + hit) * 100, .percent) }
        add("tempBytes", .io, "Temp files written", rate("temp_bytes", now, prev), .bytesPerSecond)
        add("walBytes", .io, "WAL written", rate("wal_bytes", now, prev), .bytesPerSecond)
        if g["track_io_timing"] == 1 { add("ioWait", .io, "I/O wait time", rate("io_ms", now, prev), .milliseconds) }   // milliseconds of waiting per second
        let commits = rate("commits", now, prev), rollbacks = rate("rollbacks", now, prev)
        add("tps", .work, "Transactions", commits.flatMap { c in rollbacks.map { c + $0 } }, .perSecond)
        add("rollbacks", .work, "Rollbacks", rollbacks, .perSecond)
        add("rowsRead", .work, "Rows returned", rate("tup_returned", now, prev), .perSecond)
        add("rowsWritten", .work, "Rows written", rate("tup_written", now, prev), .perSecond)
        var notes = now.notes
        if g["sees_all"] == 0 { notes.append("This user sees only its own sessions, so the session counts are partial. Grant pg_monitor to see them all.") }
        if g["track_io_timing"] != 1 { notes.append("I/O wait time needs track_io_timing = on.") }
        return LoadSnapshot(metrics: m, cores: now.cores, notes: notes, measuring: measuring)
    }

    static func oracle(_ now: LoadReading, previous prev: LoadReading?) -> LoadSnapshot {
        var m: [LoadMetric] = []
        func add(_ id: String, _ g: LoadGroup, _ title: String, _ v: Double?, _ u: LoadUnit) { if let v { m.append(LoadMetric(id: id, group: g, title: title, value: v, unit: u)) } }
        let g = now.gauges
        func r(_ key: String) -> Double? { rate(key, now, prev) }
        func delta(_ key: String) -> Double? {
            guard let prev, let a = prev.counters[key], let b = now.counters[key], b >= a, now.time.timeIntervalSince(prev.time) >= 0.5 else { return nil }
            return b - a
        }
        // host CPU: the share of the time the CPUs were busy (v$osstat counts centiseconds over all CPUs)
        if let busy = delta("BUSY_TIME"), let idle = delta("IDLE_TIME"), busy + idle > 0 {
            add("hostCPU", .cpu, "Host CPU", min(100, max(0, busy / (busy + idle) * 100)), .percent)
            if let wait = delta("IOWAIT_TIME") { add("cpuIOWait", .cpu, "CPU waiting for I/O", min(100, max(0, wait / (busy + idle) * 100)), .percent) }
        }
        add("dbCPU", .cpu, "Database CPU (cores busy)", r("DB CPU").map { $0 / 1_000_000 }, .cores)                  // microseconds of CPU per second
        add("osLoad", .cpu, "Load average", g["LOAD"], .load)
        add("aas", .sessions, "Average active sessions", r("DB time").map { $0 / 1_000_000 }, .cores)             // microseconds of DB time per second
        add("active", .sessions, "Active sessions", g["active"], .count)
        add("cpuSessions", .sessions, "Sessions on CPU", g["on_cpu"], .count)
        add("waitIO", .sessions, "Waiting on I/O", g["wait_io"], .count)
        add("waitLock", .sessions, "Waiting on locks", g["wait_lock"], .count)
        add("waitOther", .sessions, "Waiting on other", g["wait_other"], .count)
        add("diskReads", .io, "Disk reads", r("physical read total bytes"), .bytesPerSecond)
        add("diskWrites", .io, "Disk writes", r("physical write total bytes"), .bytesPerSecond)
        add("readIOPS", .io, "Read requests", r("physical read total IO requests"), .perSecond)
        add("writeIOPS", .io, "Write requests", r("physical write total IO requests"), .perSecond)
        if let waits = delta("seq_waits"), waits > 0, let us = delta("seq_us") { add("readLatency", .io, "Read latency", us / waits / 1000, .milliseconds) }   // one single-block read
        add("redo", .io, "Redo generated", r("redo size"), .bytesPerSecond)
        if let logical = delta("session logical reads"), logical > 0, let physical = delta("physical reads") { add("cacheHit", .io, "Cache hit", min(100, max(0, (1 - physical / logical) * 100)), .percent) }
        add("tps", .work, "Transactions", r("user commits").flatMap { c in (r("user rollbacks") ?? 0) + c }, .perSecond)
        add("executions", .work, "Executions", r("execute count"), .perSecond)
        add("logicalReads", .work, "Logical reads", r("session logical reads"), .perSecond)
        return LoadSnapshot(metrics: m, cores: now.cores, notes: now.notes, measuring: prev == nil)
    }

    // MARK: judging

    struct Thresholds: Sendable {
        var cpuWarn = 85.0, cpuCritical = 95.0                       // host CPU %
        var perCoreWarn = 1.0, perCoreCritical = 2.0                 // active sessions or load per core
        var latencyWarnMs = 20.0, latencyCriticalMs = 50.0           // one single-block read
        var connWarn = 80.0, connCritical = 95.0                     // % of max_connections
        var waitShare = 0.5, waitMinSessions = 4.0                   // half of the active sessions waiting, from this many
        var lockWaiters = 3.0
        var cacheWarn = 90.0, cacheMinBlocksPerSecond = 100.0
    }

    static func assess(_ s: LoadSnapshot, _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        func v(_ id: String) -> Double? { s.metric(id)?.value }
        if let cpu = v("hostCPU") {
            if cpu >= t.cpuCritical { out.append(HealthIssue(severity: .critical, text: "Host CPU is at \(Int(cpu.rounded())) %: there is no room left.")) }
            else if cpu >= t.cpuWarn { out.append(HealthIssue(severity: .warning, text: "Host CPU is at \(Int(cpu.rounded())) %.")) }
        }
        if let cores = s.cores.map(Double.init), cores > 0 {
            for (id, what) in [("aas", "active sessions"), ("osLoad", "load")] {
                guard let x = v(id) else { continue }
                let per = x / cores
                if per >= t.perCoreCritical { out.append(HealthIssue(severity: .critical, text: "About \(String(format: "%.1f", x)) \(what) on \(Int(cores)) core\(cores == 1 ? "" : "s"): queues form faster than they clear.")) }
                else if per >= t.perCoreWarn { out.append(HealthIssue(severity: .warning, text: "About \(String(format: "%.1f", x)) \(what) on \(Int(cores)) core\(cores == 1 ? "" : "s"): every core is busy.")) }
            }
        }
        if let ms = v("readLatency") {
            if ms >= t.latencyCriticalMs { out.append(HealthIssue(severity: .critical, text: "A single-block read takes \(Int(ms.rounded())) ms: the storage is struggling.")) }
            else if ms >= t.latencyWarnMs { out.append(HealthIssue(severity: .warning, text: "A single-block read takes \(Int(ms.rounded())) ms: slower than a healthy disk.")) }
        }
        if let use = v("connUse") {
            if use >= t.connCritical { out.append(HealthIssue(severity: .critical, text: "\(Int(use.rounded())) % of the connections are in use: new logins will be refused soon.")) }
            else if use >= t.connWarn { out.append(HealthIssue(severity: .warning, text: "\(Int(use.rounded())) % of the connections are in use.")) }
        }
        if let active = v("active"), active >= t.waitMinSessions, let onCPU = v("cpuSessions"), (active - onCPU) / active >= t.waitShare {
            out.append(HealthIssue(severity: .warning, text: "\(Int(active - onCPU)) of \(Int(active)) active sessions are waiting, not working: look at Wait events."))
        }
        if let locks = v("waitLock"), locks >= t.lockWaiters { out.append(HealthIssue(severity: .warning, text: "\(Int(locks)) sessions are waiting on locks: see the Lock tree.")) }
        if let hit = v("cacheHit"), s.metric("diskReads").map({ $0.value >= t.cacheMinBlocksPerSecond * 8192 }) ?? false, hit < t.cacheWarn {
            out.append(HealthIssue(severity: .warning, text: "Only \(Int(hit.rounded())) % of the reads come from the cache while the disk is busy."))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

// MARK: queries

extension PostgresDirect {
    /// One row: cumulative counters of all databases (pg_stat_database, pg_stat_wal) and the sessions now, split by what they are doing.
    static let loadSQL = """
    SELECT d.commits, d.rollbacks, d.blks_read, d.blks_hit, d.tup_returned, d.tup_written, d.temp_bytes, d.io_ms,
           a.connections, a.active, a.on_cpu, a.wait_io, a.wait_lock, a.wait_other, a.idle_xact,
           COALESCE(w.wal_bytes, 0)::float8 AS wal_bytes,
           current_setting('max_connections')::float8 AS max_connections, current_setting('block_size')::float8 AS block_size,
           (current_setting('track_io_timing') = 'on') AS track_io_timing,
           COALESCE((SELECT rolsuper OR pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER') FROM pg_roles WHERE rolname = current_user), false) AS sees_all
      FROM (SELECT COALESCE(SUM(xact_commit), 0)::float8 AS commits, COALESCE(SUM(xact_rollback), 0)::float8 AS rollbacks,
                   COALESCE(SUM(blks_read), 0)::float8 AS blks_read, COALESCE(SUM(blks_hit), 0)::float8 AS blks_hit,
                   COALESCE(SUM(tup_returned), 0)::float8 AS tup_returned,
                   COALESCE(SUM(tup_inserted + tup_updated + tup_deleted), 0)::float8 AS tup_written,
                   COALESCE(SUM(temp_bytes), 0)::float8 AS temp_bytes,
                   COALESCE(SUM(blk_read_time + blk_write_time), 0)::float8 AS io_ms
              FROM pg_stat_database) d,
           (SELECT COUNT(*)::float8 AS connections,
                   COUNT(*) FILTER (WHERE state = 'active')::float8 AS active,
                   COUNT(*) FILTER (WHERE state = 'active' AND wait_event IS NULL)::float8 AS on_cpu,
                   COUNT(*) FILTER (WHERE state = 'active' AND wait_event_type = 'IO')::float8 AS wait_io,
                   COUNT(*) FILTER (WHERE state = 'active' AND wait_event_type = 'Lock')::float8 AS wait_lock,
                   COUNT(*) FILTER (WHERE state = 'active' AND wait_event IS NOT NULL AND wait_event_type NOT IN ('IO', 'Lock'))::float8 AS wait_other,
                   COUNT(*) FILTER (WHERE state LIKE 'idle in transaction%')::float8 AS idle_xact
              FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()) a
      LEFT JOIN (SELECT wal_bytes FROM pg_stat_wal) w ON true
    """

    static func loadReading(_ db: DirectDatabase, password: String) async throws -> LoadReading {
        try await withConnection(db, password: password) { conn in
            guard let r = try await rows(conn, loadSQL).first else { throw BackendError.invalid("The server returned no load figures.") }
            func d(_ c: String) throws -> Double { try r[c].decode(Double.self) }
            var out = LoadReading(time: Date(), kind: .postgres)
            for c in ["commits", "rollbacks", "blks_read", "blks_hit", "tup_returned", "tup_written", "temp_bytes", "wal_bytes"] { out.counters[c] = try d(c) }
            out.counters["io_ms"] = try d("io_ms")
            for c in ["connections", "active", "on_cpu", "wait_io", "wait_lock", "wait_other", "idle_xact", "max_connections", "block_size"] { out.gauges[c] = try d(c) }
            out.gauges["track_io_timing"] = try r["track_io_timing"].decode(Bool.self) ? 1 : 0
            out.gauges["sees_all"] = try r["sees_all"].decode(Bool.self) ? 1 : 0
            return out
        }
    }
}

extension OracleDirect {
    /// Cumulative since the instance started; the rates are differences between two readings. These work in a pluggable database too.
    static let loadSysstatSQL = """
    SELECT name AS N, value AS V FROM v$sysstat WHERE name IN ('physical read total bytes', 'physical write total bytes', 'physical read total IO requests',
           'physical write total IO requests', 'redo size', 'user commits', 'user rollbacks', 'execute count', 'session logical reads', 'physical reads')
    """
    static let loadOsstatSQL = "SELECT stat_name AS N, value AS V FROM v$osstat WHERE stat_name IN ('BUSY_TIME', 'IDLE_TIME', 'IOWAIT_TIME', 'NUM_CPUS', 'LOAD')"
    static let loadTimeModelSQL = "SELECT stat_name AS N, value AS V FROM v$sys_time_model WHERE stat_name IN ('DB time', 'DB CPU')"
    static let loadReadEventSQL = "SELECT total_waits AS W, time_waited_micro AS T FROM v$system_event WHERE event = 'db file sequential read'"
    static let loadSessionsSQL = """
    SELECT COUNT(*) AS ACTIVE,
           NVL(SUM(CASE WHEN state <> 'WAITING' THEN 1 ELSE 0 END), 0) AS ON_CPU,
           NVL(SUM(CASE WHEN state = 'WAITING' AND wait_class IN ('User I/O', 'System I/O') THEN 1 ELSE 0 END), 0) AS WAIT_IO,
           NVL(SUM(CASE WHEN state = 'WAITING' AND wait_class = 'Application' THEN 1 ELSE 0 END), 0) AS WAIT_LOCK,
           NVL(SUM(CASE WHEN state = 'WAITING' AND wait_class NOT IN ('User I/O', 'System I/O', 'Application') THEN 1 ELSE 0 END), 0) AS WAIT_OTHER
      FROM v$session
     WHERE type = 'USER' AND status = 'ACTIVE' AND sid <> SYS_CONTEXT('USERENV', 'SID') AND NOT (state = 'WAITING' AND wait_class = 'Idle')
    """

    static func loadReading(_ db: DirectDatabase, password: String) async throws -> LoadReading {
        try await withConnection(db, password: password) { conn in
            var out = LoadReading(time: Date(), kind: .oracle)
            func pairs(_ sql: String) async throws -> [(String, Double)] {
                try await rows(conn, sql).compactMap { r in
                    guard let n = try? r["N"].decode(String.self), let v = try? r["V"].decode(Double.self) else { return nil }
                    return (n, v)
                }
            }
            do {
                for (n, v) in try await pairs(loadSysstatSQL) { out.counters[n] = v }
                for (n, v) in try await pairs(loadOsstatSQL) {
                    if n == "NUM_CPUS" { out.cores = Int(v) } else if n == "LOAD" { out.gauges["LOAD"] = v } else { out.counters[n] = v }
                }
                for (n, v) in try await pairs(loadTimeModelSQL) { out.counters[n] = v }
                if let e = try await rows(conn, loadReadEventSQL).first, let w = try? e["W"].decode(Double.self), let t = try? e["T"].decode(Double.self) { out.counters["seq_waits"] = w; out.counters["seq_us"] = t }
            } catch where isMissingPrivilege(error) {
                throw BackendError.invalid("This Oracle user cannot read v$sysstat, v$osstat, v$sys_time_model or v$system_event. Grant them: GRANT SELECT_CATALOG_ROLE TO <user>;")
            }
            if let r = try await rows(conn, loadSessionsSQL).first {
                for (k, c) in [("active", "ACTIVE"), ("on_cpu", "ON_CPU"), ("wait_io", "WAIT_IO"), ("wait_lock", "WAIT_LOCK"), ("wait_other", "WAIT_OTHER")] { out.gauges[k] = (try? r[c].decode(Double.self)) ?? 0 }
            }
            if out.counters["BUSY_TIME"] == nil { out.notes.append("This server does not report host CPU time (v$osstat).") }
            return out
        }
    }
}
