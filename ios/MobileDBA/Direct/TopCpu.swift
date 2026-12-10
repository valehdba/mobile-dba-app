import Foundation
import OracleNIO
import PostgresNIO

// F87: top SQL by CPU. Oracle keeps the CPU time of every statement (v$sqlstats.cpu_time). PostgreSQL does not: pg_stat_statements has no CPU column, so the
// CPU is estimated as the execution time minus the time spent reading and writing data files (needs track_io_timing; without it the estimate is the whole
// execution time and the screen says so). The estimate still contains lock and other waits, which is why it is called an estimate everywhere.
// Read-only, both engines. "Right now" (sessions on CPU at this moment) comes from the session wait sampler of F86.

struct CpuStatement: Equatable, Identifiable, Sendable {
    let id: String                  // sql_id (Oracle) or queryid (PostgreSQL), plus the user/database for PostgreSQL where one queryid can repeat
    let user: String?
    let database: String?
    let query: String
    let calls: Int64
    let cpuMs: Double
    let elapsedMs: Double
    let logicalReads: Int64?
    /// Share of the CPU of all recorded statements (percent).
    let shareOfCpu: Double

    var cpuPerCallMs: Double { calls > 0 ? cpuMs / Double(calls) : 0 }
    /// How much of the elapsed time was CPU (percent): low means the statement mostly waits.
    var cpuOfElapsed: Double { elapsedMs > 0 ? min(100, 100 * cpuMs / elapsedMs) : 0 }
}

struct TopCpu: Equatable, Sendable {
    let source: String
    let available: Bool
    let reason: String?
    let estimated: Bool             // PostgreSQL: CPU = execution time - I/O time
    let ioTimingOff: Bool           // PostgreSQL: track_io_timing is off, so nothing could be subtracted
    let statsSinceSeconds: Double?
    let totalCpuMs: Double
    let statements: [CpuStatement]

    static func unavailable(_ source: String, _ reason: String) -> TopCpu {
        TopCpu(source: source, available: false, reason: reason, estimated: false, ioTimingOff: false, statsSinceSeconds: nil, totalCpuMs: 0, statements: [])
    }
}

enum TopCpuRules {
    struct Thresholds: Sendable {
        var warnShare = 30.0            // one statement uses this share of all recorded CPU
        var criticalShare = 60.0
        var lowCpuOfElapsed = 20.0      // used for the "mostly waiting" note
    }

    /// Biggest CPU first; the id breaks ties so the order is stable between refreshes.
    static func ranked(_ s: [CpuStatement]) -> [CpuStatement] { s.sorted { ($0.cpuMs, $1.id) > ($1.cpuMs, $0.id) } }

    static func assess(_ r: TopCpu, _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        guard r.available else { return [] }
        var out: [HealthIssue] = []
        for s in ranked(r.statements) {
            let label = "\(s.user.map { "\($0): " } ?? "")\(shorten(s.query))"
            if s.shareOfCpu >= t.criticalShare {
                out.append(HealthIssue(severity: .critical, text: "One statement uses \(Int(s.shareOfCpu.rounded()))% of all recorded CPU: \(label)"))
            } else if s.shareOfCpu >= t.warnShare {
                out.append(HealthIssue(severity: .warning, text: "One statement uses \(Int(s.shareOfCpu.rounded()))% of the recorded CPU: \(label)"))
            }
        }
        if r.ioTimingOff {
            out.append(HealthIssue(severity: .warning, text: "track_io_timing is off, so the CPU here is the whole execution time, disk waits included. Turn it on for a better estimate."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    static func shorten(_ q: String, _ n: Int = 70) -> String {
        let one = q.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > n ? String(one.prefix(n)) + "…" : one
    }

    /// Sessions that were on CPU for at least `minShare` of their active snapshots (from the F86 sampler), busiest first.
    static func onCpuNow(_ profiles: [SessionWaitProfile], minShare: Double = 0.5) -> [SessionWaitProfile] {
        profiles.filter { $0.activeSamples > 0 && $0.share(ofType: "CPU") >= minShare }
    }
}

extension PostgresDirect {
    static func topCpu(_ db: DirectDatabase, password: String, limit: Int) async throws -> TopCpu {
        guard (1 ... 100).contains(limit) else { throw BackendError.invalid("bad limit") }
        return try await withConnection(db, password: password) { conn in
            let name = try await rows(conn, "SELECT current_database() AS d").first!["d"].decode(String.self)
            let ext = try await rows(conn, "SELECT n.nspname::text AS schema, e.extversion::text AS version FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pg_stat_statements'").first
            guard let ext else {
                return .unavailable("pg_stat_statements", "pg_stat_statements is not installed in database '\(name)'. Run CREATE EXTENSION pg_stat_statements; there (and add pg_stat_statements to shared_preload_libraries, then restart, if it is not loaded yet).")
            }
            let schema = try ext["schema"].decode(String.self), version = try ext["version"].decode(String.self)
            if PGExtensionVersion.isOlder(version, than: "1.8") {
                return .unavailable("pg_stat_statements", "pg_stat_statements is installed at version \(version), which is older than this server needs (1.8 or newer). As a superuser, in database '\(name)', run: ALTER EXTENSION pg_stat_statements UPDATE;")
            }
            let timing = try await rows(conn, "SELECT current_setting('track_io_timing') = 'on' AS on").first!["on"].decode(Bool.self)
            // PostgreSQL 17 (extension 1.11) renamed blk_read_time / blk_write_time to shared_* and added local_*.
            let io = PGExtensionVersion.isOlder(version, than: "1.11") ? "blk_read_time + blk_write_time"
                                                                       : "shared_blk_read_time + shared_blk_write_time + local_blk_read_time + local_blk_write_time"
            let view = "\(RoleAdmin.quoteIdent(schema)).pg_stat_statements", infoView = "\(RoleAdmin.quoteIdent(schema)).pg_stat_statements_info"
            let sql = """
            WITH s AS (SELECT queryid, userid, dbid, query, calls, total_exec_time, GREATEST(total_exec_time - (\(io)), 0) AS cpu_ms,
                              shared_blks_hit + shared_blks_read AS gets FROM \(view)
                        WHERE query !~ '\(monitoringRegex)')
            SELECT queryid::text AS queryid, pg_get_userbyid(userid) AS "user", (SELECT datname FROM pg_database WHERE oid = dbid) AS database,
                   left(query, 2000) AS query, calls::bigint AS calls, cpu_ms::float8 AS cpu_ms, total_exec_time::float8 AS elapsed_ms, gets::bigint AS gets,
                   (100 * cpu_ms / NULLIF(sum(cpu_ms) OVER (), 0))::float8 AS share, (sum(cpu_ms) OVER ())::float8 AS total_cpu
              FROM s WHERE calls >= 1
             ORDER BY cpu_ms DESC NULLS LAST, queryid LIMIT \(limit)
            """
            let result: [PostgresRandomAccessRow]
            do { result = try await rows(conn, sql) } catch {
                if sqlState(error) == "42501" {
                    return .unavailable("pg_stat_statements", "This user may not read pg_stat_statements (installed in schema \"\(schema)\"). Grant it: GRANT USAGE ON SCHEMA \(RoleAdmin.quoteIdent(schema)) TO <user>; and GRANT pg_read_all_stats TO <user>;")
                }
                if sqlState(error) == "55000" {
                    return .unavailable("pg_stat_statements", "pg_stat_statements is installed but not loaded. Add it to shared_preload_libraries in postgresql.conf and restart PostgreSQL.")
                }
                throw error
            }
            let since = try? await rows(conn, "SELECT EXTRACT(EPOCH FROM now() - stats_reset)::float8 AS since FROM \(infoView)").first?["since"].decode(Double?.self)
            var total = 0.0
            let statements = try result.map { r -> CpuStatement in
                total = try r["total_cpu"].decode(Double?.self) ?? total
                let id = (try r["queryid"].decode(String?.self) ?? "?") + "/" + (try r["user"].decode(String?.self) ?? "?") + "/" + (try r["database"].decode(String?.self) ?? "?")
                return CpuStatement(id: id, user: try r["user"].decode(String?.self), database: try r["database"].decode(String?.self),
                                    query: try r["query"].decode(String?.self) ?? "", calls: try r["calls"].decode(Int64.self), cpuMs: try r["cpu_ms"].decode(Double.self),
                                    elapsedMs: try r["elapsed_ms"].decode(Double.self), logicalReads: try r["gets"].decode(Int64?.self),
                                    shareOfCpu: try r["share"].decode(Double?.self) ?? 0)
            }
            return TopCpu(source: "pg_stat_statements", available: true, reason: nil, estimated: true, ioTimingOff: !timing, statsSinceSeconds: since ?? nil,
                          totalCpuMs: total, statements: statements)
        }
    }
}

extension OracleDirect {
    static func topCpu(_ db: DirectDatabase, password: String, limit: Int) async throws -> TopCpu {
        guard (1 ... 100).contains(limit) else { throw BackendError.invalid("bad limit") }
        let schemaList = systemSchemas.map { "'\($0)'" }.joined(separator: ", ")
        let sql = """
        SELECT x.*, (SELECT MIN(a.parsing_schema_name) FROM v$sqlarea a WHERE a.sql_id = x.sql_id) AS SCHEMA_NAME
          FROM (WITH s AS (SELECT sql_id, sql_text, executions, elapsed_time, cpu_time, buffer_gets,
                                  RATIO_TO_REPORT(cpu_time) OVER () AS cpu_share, SUM(cpu_time) OVER () AS total_cpu FROM v$sqlstats)
                SELECT s.sql_id AS SQL_ID, s.sql_text AS SQL_TEXT, s.executions AS EXECUTIONS, s.elapsed_time AS ELAPSED_TIME, s.cpu_time AS CPU_TIME,
                       s.buffer_gets AS BUFFER_GETS, s.cpu_share AS CPU_SHARE, s.total_cpu AS TOTAL_CPU
                  FROM s
                 WHERE s.executions >= 1 AND s.cpu_time > 0
                   AND NOT REGEXP_LIKE(s.sql_text, '\(monitoringRegex)', 'i')
                   AND s.sql_id NOT IN (SELECT sql_id FROM v$sqlarea WHERE parsing_schema_name IN (\(schemaList)))
                 ORDER BY s.cpu_time DESC, s.sql_id FETCH FIRST \(limit) ROWS ONLY) x
         ORDER BY x.cpu_time DESC, x.sql_id
        """
        return try await withConnection(db, password: password) { conn in
            do {
                var total = 0.0
                let statements = try await rows(conn, sql).map { r -> CpuStatement in
                    total = (try r["TOTAL_CPU"].decode(Double?.self)).map { $0 / 1000 } ?? total
                    let cpu = (try r["CPU_TIME"].decode(Double?.self) ?? 0) / 1000
                    return CpuStatement(id: try r["SQL_ID"].decode(String.self), user: try r["SCHEMA_NAME"].decode(String?.self), database: nil,
                                        query: try r["SQL_TEXT"].decode(String?.self) ?? "", calls: Int64(try r["EXECUTIONS"].decode(Double?.self) ?? 0), cpuMs: cpu,
                                        elapsedMs: (try r["ELAPSED_TIME"].decode(Double?.self) ?? 0) / 1000, logicalReads: (try r["BUFFER_GETS"].decode(Double?.self)).map { Int64($0) },
                                        shareOfCpu: (try r["CPU_SHARE"].decode(Double?.self) ?? 0) * 100)
                }
                return TopCpu(source: "v$sqlstats", available: true, reason: nil, estimated: false, ioTimingOff: false, statsSinceSeconds: nil, totalCpuMs: total, statements: statements)
            } catch where isMissingPrivilege(error) {
                return .unavailable("v$sqlstats", grantHint)
            }
        }
    }
}
