import Foundation
import OracleNIO
import PostgresNIO

// F88: top SQL by I/O. The statements that moved the most data between the database and the disk, with the time they waited for it.
// Oracle: v$sqlstats (physical_read_bytes, physical_write_bytes, user_io_wait_time). PostgreSQL: pg_stat_statements block counters (shared and local blocks read and
// written, temp blocks for spills) times the block size, and the I/O time when track_io_timing is on. A PostgreSQL "read" is a block that was not in shared_buffers:
// the operating system cache may still have served it, so it is not always a physical disk read. Read-only, both engines.
// Oracle books the I/O of a statement run inside a PL/SQL block on the block as well, so anonymous blocks and calls are left out (they would count everything twice).
// "Doing I/O right now" comes from the session wait sampler of F86.

struct IoStatement: Equatable, Identifiable, Sendable {
    let id: String
    let user: String?
    let database: String?
    let query: String
    let calls: Int64
    let readBytes: Int64
    let writeBytes: Int64
    let tempBytes: Int64            // PostgreSQL spills to temporary files; Oracle counts them in the write bytes
    let ioTimeMs: Double?           // nil when the server does not measure it (PostgreSQL without track_io_timing)
    let elapsedMs: Double
    let cacheHitPct: Double?
    /// Share of all the I/O bytes of the recorded statements (percent).
    let shareOfIo: Double

    var totalBytes: Int64 { readBytes + writeBytes + tempBytes }
    var bytesPerCall: Int64 { calls > 0 ? totalBytes / calls : 0 }
    /// How much of the elapsed time went to I/O (percent), when it is measured.
    var ioOfElapsed: Double? { ioTimeMs.map { elapsedMs > 0 ? min(100, 100 * $0 / elapsedMs) : 0 } }
}

struct TopIo: Equatable, Sendable {
    let source: String
    let available: Bool
    let reason: String?
    let ioTimingOff: Bool           // PostgreSQL: track_io_timing is off, so no I/O time is shown
    let statsSinceSeconds: Double?
    let totalBytes: Int64
    let statements: [IoStatement]

    static func unavailable(_ source: String, _ reason: String) -> TopIo {
        TopIo(source: source, available: false, reason: reason, ioTimingOff: false, statsSinceSeconds: nil, totalBytes: 0, statements: [])
    }
}

enum TopIoRules {
    struct Thresholds: Sendable {
        var warnShare = 30.0
        var criticalShare = 60.0
        var lowCacheHit = 90.0              // percent
        var cacheMinReadBytes: Int64 = 1_073_741_824   // only judge the cache hit of a statement that read at least 1 GiB
        var spillBytes: Int64 = 1_073_741_824          // a statement that spilled at least 1 GiB to temporary files
    }

    static func ranked(_ s: [IoStatement]) -> [IoStatement] { s.sorted { ($0.totalBytes, $1.id) > ($1.totalBytes, $0.id) } }

    static func assess(_ r: TopIo, _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        guard r.available else { return [] }
        var out: [HealthIssue] = []
        for s in ranked(r.statements) {
            let label = "\(s.user.map { "\($0): " } ?? "")\(TopCpuRules.shorten(s.query))"
            if s.shareOfIo >= t.criticalShare {
                out.append(HealthIssue(severity: .critical, text: "One statement causes \(Int(s.shareOfIo.rounded()))% of all recorded I/O (\(formatBytes(s.totalBytes))): \(label)"))
            } else if s.shareOfIo >= t.warnShare {
                out.append(HealthIssue(severity: .warning, text: "One statement causes \(Int(s.shareOfIo.rounded()))% of the recorded I/O (\(formatBytes(s.totalBytes))): \(label)"))
            }
            if let hit = s.cacheHitPct, hit < t.lowCacheHit, s.readBytes >= t.cacheMinReadBytes {
                out.append(HealthIssue(severity: .warning, text: "Cache hit \(Int(hit.rounded()))% while reading \(formatBytes(s.readBytes)): \(label)"))
            }
            if s.tempBytes >= t.spillBytes {
                out.append(HealthIssue(severity: .warning, text: "Spilled \(formatBytes(s.tempBytes)) to temporary files: \(label)"))
            }
        }
        if r.ioTimingOff {
            out.append(HealthIssue(severity: .warning, text: "track_io_timing is off, so the time spent waiting for the disk is not shown. Turn it on to see it."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// Sessions that were waiting on I/O for at least `minShare` of their active snapshots (from the F86 sampler).
    static func onIoNow(_ profiles: [SessionWaitProfile], minShare: Double = 0.5) -> [SessionWaitProfile] {
        profiles.filter { $0.activeSamples > 0 && ($0.share(ofType: "IO") + $0.share(ofType: "User I/O")) >= minShare }
    }
}

extension PostgresDirect {
    static func topIo(_ db: DirectDatabase, password: String, limit: Int) async throws -> TopIo {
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
            WITH s AS (SELECT queryid, userid, dbid, query, calls, total_exec_time, (\(io)) AS io_ms,
                              ((shared_blks_read + local_blks_read) * current_setting('block_size')::bigint) AS read_b,
                              ((shared_blks_written + local_blks_written) * current_setting('block_size')::bigint) AS write_b,
                              ((temp_blks_read + temp_blks_written) * current_setting('block_size')::bigint) AS temp_b,
                              100 * shared_blks_hit::float8 / NULLIF(shared_blks_hit + shared_blks_read, 0) AS hit
                         FROM \(view) WHERE query !~ '\(monitoringRegex)'),
                 t AS (SELECT *, read_b + write_b + temp_b AS total_b FROM s)
            SELECT queryid::text AS queryid, pg_get_userbyid(userid) AS "user", (SELECT datname FROM pg_database WHERE oid = dbid) AS database,
                   left(query, 2000) AS query, calls::bigint AS calls, read_b::bigint AS read_b, write_b::bigint AS write_b, temp_b::bigint AS temp_b,
                   io_ms::float8 AS io_ms, total_exec_time::float8 AS elapsed_ms, hit::float8 AS hit,
                   (100 * total_b::float8 / NULLIF(sum(total_b) OVER (), 0))::float8 AS share, (sum(total_b) OVER ())::bigint AS total_all
              FROM t WHERE calls >= 1 AND total_b > 0
             ORDER BY total_b DESC, queryid LIMIT \(limit)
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
            var total: Int64 = 0
            let statements = try result.map { r -> IoStatement in
                total = try r["total_all"].decode(Int64?.self) ?? total
                let id = (try r["queryid"].decode(String?.self) ?? "?") + "/" + (try r["user"].decode(String?.self) ?? "?") + "/" + (try r["database"].decode(String?.self) ?? "?")
                return IoStatement(id: id, user: try r["user"].decode(String?.self), database: try r["database"].decode(String?.self), query: try r["query"].decode(String?.self) ?? "",
                                   calls: try r["calls"].decode(Int64.self), readBytes: try r["read_b"].decode(Int64.self), writeBytes: try r["write_b"].decode(Int64.self),
                                   tempBytes: try r["temp_b"].decode(Int64.self), ioTimeMs: timing ? try r["io_ms"].decode(Double?.self) : nil,
                                   elapsedMs: try r["elapsed_ms"].decode(Double.self), cacheHitPct: try r["hit"].decode(Double?.self), shareOfIo: try r["share"].decode(Double?.self) ?? 0)
            }
            return TopIo(source: "pg_stat_statements", available: true, reason: nil, ioTimingOff: !timing, statsSinceSeconds: since ?? nil, totalBytes: total, statements: statements)
        }
    }
}

extension OracleDirect {
    static func topIo(_ db: DirectDatabase, password: String, limit: Int) async throws -> TopIo {
        guard (1 ... 100).contains(limit) else { throw BackendError.invalid("bad limit") }
        let schemaList = systemSchemas.map { "'\($0)'" }.joined(separator: ", ")
        let sql = """
        SELECT x.*, (SELECT MIN(a.parsing_schema_name) FROM v$sqlarea a WHERE a.sql_id = x.sql_id) AS SCHEMA_NAME
          FROM (WITH s AS (SELECT sql_id, sql_text, executions, elapsed_time, user_io_wait_time, buffer_gets, disk_reads, physical_read_bytes, physical_write_bytes,
                                  physical_read_bytes + physical_write_bytes AS io_bytes,
                                  RATIO_TO_REPORT(physical_read_bytes + physical_write_bytes) OVER () AS io_share, SUM(physical_read_bytes + physical_write_bytes) OVER () AS total_io
                             FROM v$sqlstats WHERE NOT REGEXP_LIKE(sql_text, '^[[:space:]]*(BEGIN|DECLARE|CALL)([[:space:]]|$)', 'i'))
                SELECT s.sql_id AS SQL_ID, s.sql_text AS SQL_TEXT, s.executions AS EXECUTIONS, s.elapsed_time AS ELAPSED_TIME, s.user_io_wait_time AS IO_WAIT,
                       s.buffer_gets AS BUFFER_GETS, s.disk_reads AS DISK_READS, s.physical_read_bytes AS READ_B, s.physical_write_bytes AS WRITE_B,
                       s.io_bytes AS IO_BYTES, s.io_share AS IO_SHARE, s.total_io AS TOTAL_IO
                  FROM s
                 WHERE s.executions >= 1 AND s.io_bytes > 0
                   AND NOT REGEXP_LIKE(s.sql_text, '\(monitoringRegex)', 'i')
                   AND s.sql_id NOT IN (SELECT sql_id FROM v$sqlarea WHERE parsing_schema_name IN (\(schemaList)))
                 ORDER BY s.io_bytes DESC, s.sql_id FETCH FIRST \(limit) ROWS ONLY) x
         ORDER BY x.io_bytes DESC, x.sql_id
        """
        return try await withConnection(db, password: password) { conn in
            do {
                var total: Int64 = 0
                let statements = try await rows(conn, sql).map { r -> IoStatement in
                    total = (try r["TOTAL_IO"].decode(Double?.self)).map { Int64($0) } ?? total
                    let gets = try r["BUFFER_GETS"].decode(Double?.self) ?? 0, reads = try r["DISK_READS"].decode(Double?.self) ?? 0
                    return IoStatement(id: try r["SQL_ID"].decode(String.self), user: try r["SCHEMA_NAME"].decode(String?.self), database: nil,
                                       query: try r["SQL_TEXT"].decode(String?.self) ?? "", calls: Int64(try r["EXECUTIONS"].decode(Double?.self) ?? 0),
                                       readBytes: Int64(try r["READ_B"].decode(Double?.self) ?? 0), writeBytes: Int64(try r["WRITE_B"].decode(Double?.self) ?? 0), tempBytes: 0,
                                       ioTimeMs: (try r["IO_WAIT"].decode(Double?.self)).map { $0 / 1000 }, elapsedMs: (try r["ELAPSED_TIME"].decode(Double?.self) ?? 0) / 1000,
                                       cacheHitPct: gets > 0 ? max(0, 100 * (1 - reads / gets)) : nil, shareOfIo: (try r["IO_SHARE"].decode(Double?.self) ?? 0) * 100)
                }
                return TopIo(source: "v$sqlstats", available: true, reason: nil, ioTimingOff: false, statsSinceSeconds: nil, totalBytes: total, statements: statements)
            } catch where isMissingPrivilege(error) {
                return .unavailable("v$sqlstats", grantHint)
            }
        }
    }
}
