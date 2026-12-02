import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import PostgresNIO

/// PostgreSQL straight from the phone. The analysis is the Swift port of backend/app/db/base.py, waits.py and replication.py.
enum PostgresDirect {
    static let logger: Logger = {
        var l = Logger(label: "mobiledba.pg")
        l.logLevel = .critical
        return l
    }()

    // MARK: connection

    static func tls(_ mode: TLSMode) throws -> PostgresConnection.Configuration.TLS {
        switch mode {
        case .off: return .disable
        case .on: return .require(try NIOSSLContext(configuration: .makeClientConfiguration()))
        case .onUnverified:
            var c = TLSConfiguration.makeClientConfiguration()
            c.certificateVerification = .none
            return .require(try NIOSSLContext(configuration: c))
        }
    }

    static func withConnection<T>(_ db: DirectDatabase, password: String, _ body: (PostgresConnection) async throws -> T) async throws -> T {
        var config = PostgresConnection.Configuration(host: db.host, port: db.port, username: db.username, password: password,
                                                      database: db.database, tls: try tls(db.tls))
        config.options.connectTimeout = .seconds(8)
        let conn = try await PostgresConnection.connect(on: MultiThreadedEventLoopGroup.singleton.next(), configuration: config,
                                                        id: 1, logger: logger)
        do {
            _ = try await conn.query(PostgresQuery(unsafeSQL: "SET statement_timeout = '20s'"), logger: logger).collect()
            let result = try await body(conn)
            try? await conn.close()
            return result
        } catch {
            try? await conn.close()
            throw error
        }
    }

    static func rows(_ conn: PostgresConnection, _ sql: String) async throws -> [PostgresRandomAccessRow] {
        var out: [PostgresRandomAccessRow] = []
        for try await row in try await conn.query(PostgresQuery(unsafeSQL: sql), logger: logger) { out.append(row.makeRandomAccess()) }
        return out
    }

    private static func sqlState(_ error: Error) -> String? { (error as? PSQLError)?.serverInfo?[.sqlState] }

    // MARK: sessions

    static let sessionsSQL = """
    SELECT pid::text AS id, usename AS "user", datname AS database, application_name AS application, client_addr::text AS client, state,
           concat_ws(':', wait_event_type, wait_event) AS wait_event,
           EXTRACT(EPOCH FROM (now() - CASE WHEN state = 'active' THEN query_start ELSE state_change END))::float8 AS duration_seconds,
           left(query, 4000) AS query,
           ARRAY(SELECT b::text FROM unnest(pg_blocking_pids(pid)) AS b) AS blocked_by
      FROM pg_stat_activity
     WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()
    """

    static func sessions(_ db: DirectDatabase, password: String) async throws -> [DBSession] {
        try await withConnection(db, password: password) { conn in
            let result = try await rows(conn, sessionsSQL).map { r -> DBSession in
                let wait = try r["wait_event"].decode(String?.self)
                return DBSession(id: try r["id"].decode(String.self), user: try r["user"].decode(String?.self),
                                 database: try r["database"].decode(String?.self), application: try r["application"].decode(String?.self),
                                 client: try r["client"].decode(String?.self), state: try r["state"].decode(String?.self),
                                 waitEvent: (wait?.isEmpty ?? true) ? nil : wait, durationSeconds: try r["duration_seconds"].decode(Double?.self),
                                 query: try r["query"].decode(String?.self), blockedBy: try r["blocked_by"].decode([String].self), blocking: [])
            }
            return Analysis.linkBlockers(result)
        }
    }

    // MARK: wait events

    static let waitsSQL = """
    SELECT coalesce(wait_event_type, 'CPU') AS wait_type, coalesce(wait_event, 'on CPU / running') AS wait_event, count(*)::int AS sessions
      FROM pg_stat_activity
     WHERE backend_type = 'client backend' AND state = 'active' AND pid <> pg_backend_pid()
     GROUP BY 1, 2
    """

    static func waitSummary(_ db: DirectDatabase, password: String, samples: Int, intervalMs: Int) async throws -> WaitSummary {
        guard (1 ... 50).contains(samples), (50 ... 1000).contains(intervalMs), samples * intervalMs <= 5000 else {
            throw BackendError.invalid("samples * interval must be at most 5 seconds")
        }
        return try await withConnection(db, password: password) { conn in
            var taken: [[Analysis.WaitSample]] = []
            for i in 0 ..< samples {
                if i > 0 { try await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000) }
                taken.append(try await rows(conn, waitsSQL).map {
                    Analysis.WaitSample(waitType: try $0["wait_type"].decode(String.self), waitEvent: try $0["wait_event"].decode(String.self),
                                        sessions: try $0["sessions"].decode(Int.self))
                })
            }
            return Analysis.summarizeWaits(taken, intervalMs: intervalMs)
        }
    }

    // MARK: replication

    static func replication(_ db: DirectDatabase, password: String) async throws -> ReplicationStatus {
        try await withConnection(db, password: password) { conn in
            let inRecovery = try await rows(conn, "SELECT pg_is_in_recovery() AS r").first!["r"].decode(Bool.self)
            let cur = inRecovery ? "pg_last_wal_replay_lsn()" : "pg_current_wal_lsn()"
            let replicas = try await rows(conn, """
            SELECT application_name AS name, client_addr::text AS client, state, sync_state,
                   pg_wal_lsn_diff(\(cur), sent_lsn)::bigint AS sent_lag_bytes, pg_wal_lsn_diff(\(cur), write_lsn)::bigint AS write_lag_bytes,
                   pg_wal_lsn_diff(\(cur), flush_lsn)::bigint AS flush_lag_bytes, pg_wal_lsn_diff(\(cur), replay_lsn)::bigint AS replay_lag_bytes,
                   EXTRACT(EPOCH FROM write_lag)::float8 AS write_lag_seconds, EXTRACT(EPOCH FROM flush_lag)::float8 AS flush_lag_seconds,
                   EXTRACT(EPOCH FROM replay_lag)::float8 AS replay_lag_seconds
              FROM pg_stat_replication
            """).map { r in
                Analysis.ReplicaRow(
                    name: try r["name"].decode(String?.self) ?? "", client: try r["client"].decode(String?.self),
                    state: try r["state"].decode(String?.self), syncState: try r["sync_state"].decode(String?.self),
                    sentLagBytes: try r["sent_lag_bytes"].decode(Int64?.self), writeLagBytes: try r["write_lag_bytes"].decode(Int64?.self),
                    flushLagBytes: try r["flush_lag_bytes"].decode(Int64?.self), replayLagBytes: try r["replay_lag_bytes"].decode(Int64?.self),
                    writeLagSeconds: try r["write_lag_seconds"].decode(Double?.self), flushLagSeconds: try r["flush_lag_seconds"].decode(Double?.self),
                    replayLagSeconds: try r["replay_lag_seconds"].decode(Double?.self))
            }
            let slots = try await rows(conn, """
            SELECT slot_name, slot_type, active, pg_wal_lsn_diff(\(cur), restart_lsn)::bigint AS retained_bytes, wal_status,
                   safe_wal_size::bigint AS safe_wal_size
              FROM pg_replication_slots
            """).map { r in
                Analysis.SlotRow(slotName: try r["slot_name"].decode(String.self), slotType: try r["slot_type"].decode(String.self),
                                 active: try r["active"].decode(Bool.self), retainedBytes: try r["retained_bytes"].decode(Int64?.self),
                                 walStatus: try r["wal_status"].decode(String?.self), safeWalSize: try r["safe_wal_size"].decode(Int64?.self))
            }
            var standby: Analysis.StandbyRow?
            if inRecovery {
                let r = try await rows(conn, """
                SELECT (SELECT status FROM pg_stat_wal_receiver LIMIT 1) AS receiver_status,
                       (SELECT sender_host FROM pg_stat_wal_receiver LIMIT 1) AS sender_host,
                       CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn() THEN 0
                            ELSE EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp()) END::float8 AS replay_lag_seconds,
                       EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp())::float8 AS last_replay_age_seconds,
                       pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())::bigint AS replay_backlog_bytes,
                       pg_is_wal_replay_paused() AS replay_paused
                """).first!
                standby = Analysis.StandbyRow(
                    receiverStatus: try r["receiver_status"].decode(String?.self), senderHost: try r["sender_host"].decode(String?.self),
                    replayLagSeconds: try r["replay_lag_seconds"].decode(Double?.self),
                    lastReplayAgeSeconds: try r["last_replay_age_seconds"].decode(Double?.self),
                    replayBacklogBytes: try r["replay_backlog_bytes"].decode(Int64?.self), replayPaused: try r["replay_paused"].decode(Bool.self))
            }
            return Analysis.buildReplicationStatus(role: inRecovery ? "standby" : "primary", replicas: replicas, slots: slots, standby: standby)
        }
    }

    // MARK: top SQL (pg_stat_statements)

    static let orderExpr: [SqlOrder: String] = [
        .totalTime: "total_exec_time", .meanTime: "mean_exec_time", .calls: "calls", .rows: "rows", .reads: "shared_blks_read",
        .gets: "(shared_blks_hit + shared_blks_read)", .temp: "(temp_blks_read + temp_blks_written)", .wal: "wal_bytes",
    ]
    // Monitoring queries (this app's own, exporters, psql \d ...) would drown the real workload.
    static let monitoringRegex = "(pg_stat_activity|pg_stat_replication|pg_replication_slots|pg_stat_wal_receiver|pg_stat_statements|pg_blocking_pids|pg_is_in_recovery|pg_current_wal_lsn|pg_last_wal)"

    static func topSql(_ db: DirectDatabase, password: String, order: SqlOrder, limit: Int, minCalls: Int = 1,
                       includeMonitoring: Bool = false) async throws -> TopSql {
        guard let expr = orderExpr[order] else { throw BackendError.unsupported("Ordering by \(order.label) is not available for PostgreSQL.") }
        guard (1 ... 100).contains(limit), minCalls >= 1 else { throw BackendError.invalid("bad limit or min calls") }
        return try await withConnection(db, password: password) { conn in
            let name = try await rows(conn, "SELECT current_database() AS d").first!["d"].decode(String.self)
            // Where the extension lives matters: it is often installed in a schema that is not on the search path ("extensions", "monitoring"), and an
            // old version stays behind when the server is upgraded without ALTER EXTENSION ... UPDATE. Both made Top SQL fail with a bare "does not exist".
            let ext = try await rows(conn, "SELECT n.nspname::text AS schema, e.extversion::text AS version FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pg_stat_statements'").first
            if ext == nil {
                return TopSql(source: "pg_stat_statements", available: false, reason: "pg_stat_statements is not installed in database '\(name)'. Run CREATE EXTENSION pg_stat_statements; there (and add pg_stat_statements to shared_preload_libraries, then restart, if it is not loaded yet).",
                              orderBy: order.rawValue, statsSinceSeconds: nil, evicted: nil, limitedVisibility: false, statements: [])
            }
            let schema = try ext!["schema"].decode(String.self), version = try ext!["version"].decode(String.self)
            if PGExtensionVersion.isOlder(version, than: "1.8") {
                return TopSql(source: "pg_stat_statements", available: false,
                              reason: "pg_stat_statements is installed at version \(version), which is older than this server needs (1.8 or newer). That usually means the server was upgraded and the extension was not. As a superuser, in database '\(name)', run: ALTER EXTENSION pg_stat_statements UPDATE;",
                              orderBy: order.rawValue, statsSinceSeconds: nil, evicted: nil, limitedVisibility: false, statements: [])
            }
            let view = "\(RoleAdmin.quoteIdent(schema)).pg_stat_statements", infoView = "\(RoleAdmin.quoteIdent(schema)).pg_stat_statements_info"
            let sql = """
            SELECT queryid::text AS queryid, pg_get_userbyid(userid) AS "user", (SELECT datname FROM pg_database WHERE oid = dbid) AS database,
                   left(query, 2000) AS query, calls::bigint AS calls, total_exec_time::float8 AS total_ms, mean_exec_time::float8 AS mean_ms,
                   max_exec_time::float8 AS max_ms, stddev_exec_time::float8 AS stddev_ms, rows::bigint AS rows,
                   (rows::float8 / NULLIF(calls, 0))::float8 AS rows_per_call,
                   (100 * total_exec_time / NULLIF((SELECT sum(total_exec_time) FROM \(view)), 0))::float8 AS pct_of_total_time,
                   (100 * shared_blks_hit::float8 / NULLIF(shared_blks_hit + shared_blks_read, 0))::float8 AS cache_hit_pct,
                   (shared_blks_read * current_setting('block_size')::bigint)::bigint AS shared_read_bytes,
                   (shared_blks_hit + shared_blks_read)::bigint AS logical_reads,
                   ((temp_blks_read + temp_blks_written) * current_setting('block_size')::bigint)::bigint AS temp_bytes,
                   wal_bytes::bigint AS wal_bytes
              FROM \(view)
             WHERE calls >= \(minCalls) AND (\(includeMonitoring ? "true" : "false") OR query !~ '\(monitoringRegex)')
             ORDER BY \(expr) DESC NULLS LAST, queryid LIMIT \(limit)
            """
            let result: [PostgresRandomAccessRow]
            do { result = try await rows(conn, sql) } catch {
                if sqlState(error) == "42501" {   // insufficient_privilege: usually no USAGE on the schema the extension lives in
                    return TopSql(source: "pg_stat_statements", available: false,
                                  reason: "This user may not read pg_stat_statements (installed in schema \"\(schema)\"). Grant it: GRANT USAGE ON SCHEMA \(RoleAdmin.quoteIdent(schema)) TO <user>; and GRANT pg_read_all_stats TO <user>;",
                                  orderBy: order.rawValue, statsSinceSeconds: nil, evicted: nil, limitedVisibility: false, statements: [])
                }
                if sqlState(error) == "55000" {  // object_not_in_prerequisite_state: installed but not loaded
                    return TopSql(source: "pg_stat_statements", available: false,
                                  reason: "pg_stat_statements is installed but not loaded. Add it to shared_preload_libraries in postgresql.conf and restart PostgreSQL.",
                                  orderBy: order.rawValue, statsSinceSeconds: nil, evicted: nil, limitedVisibility: false, statements: [])
                }
                throw error
            }
            let info = try await rows(conn, "SELECT EXTRACT(EPOCH FROM now() - stats_reset)::float8 AS since, dealloc FROM \(infoView)").first
            let statements = try result.map { r in
                StatementStat(
                    queryid: try r["queryid"].decode(String?.self), user: try r["user"].decode(String?.self), database: try r["database"].decode(String?.self),
                    query: try r["query"].decode(String?.self) ?? "", calls: try r["calls"].decode(Int64.self), totalMs: try r["total_ms"].decode(Double.self),
                    meanMs: try r["mean_ms"].decode(Double.self), maxMs: try r["max_ms"].decode(Double?.self), stddevMs: try r["stddev_ms"].decode(Double?.self),
                    cpuMs: nil, rows: try r["rows"].decode(Int64.self), rowsPerCall: try r["rows_per_call"].decode(Double?.self) ?? 0,
                    pctOfTotalTime: try r["pct_of_total_time"].decode(Double?.self) ?? 0, cacheHitPct: try r["cache_hit_pct"].decode(Double?.self),
                    sharedReadBytes: try r["shared_read_bytes"].decode(Int64?.self), logicalReads: try r["logical_reads"].decode(Int64?.self),
                    tempBytes: try r["temp_bytes"].decode(Int64?.self), walBytes: try r["wal_bytes"].decode(Int64?.self))
            }
            return TopSql(source: "pg_stat_statements", available: true, reason: nil, orderBy: order.rawValue,
                          statsSinceSeconds: try info?["since"].decode(Double?.self), evicted: try info?["dealloc"].decode(Int?.self),
                          limitedVisibility: statements.contains { $0.query == "<insufficient privilege>" }, statements: statements)
        }
    }

    // MARK: kill, test

    static func kill(_ db: DirectDatabase, password: String, sessionID: String, mode: KillMode) async throws -> String {
        guard let pid = Int(sessionID), pid > 0 else { throw BackendError.invalid("bad session id") }
        let fn = mode == .cancel ? "pg_cancel_backend" : "pg_terminate_backend"
        return try await withConnection(db, password: password) { conn in
            let ok = try await rows(conn, "SELECT \(fn)(\(pid)) AS ok").first!["ok"].decode(Bool.self)
            return "\(fn)(\(pid)) -> \(ok)"
        }
    }

    /// Connects and reports what this role can see, so a bad password or a missing grant shows up when the database is added.
    static func test(_ db: DirectDatabase, password: String) async throws -> String {
        try await withConnection(db, password: password) { conn in
            let version = try await rows(conn, "SELECT current_setting('server_version') AS v").first!["v"].decode(String.self)
            let monitor = try await rows(conn, "SELECT pg_has_role(current_user, 'pg_monitor', 'member') AS m").first!["m"].decode(Bool.self)
            let signal = try await rows(conn, "SELECT pg_has_role(current_user, 'pg_signal_backend', 'member') AS m").first!["m"].decode(Bool.self)
            let statements = !(try await rows(conn, "SELECT 1 AS x FROM pg_extension WHERE extname = 'pg_stat_statements'").isEmpty)
            return "Connected to PostgreSQL \(version).\n"
                + (monitor ? "✓ pg_monitor: full session and replication detail.\n" : "• No pg_monitor: other users' queries and replication detail will be hidden.\n")
                + (signal ? "✓ pg_signal_backend: can cancel/terminate.\n" : "• No pg_signal_backend: cancel/terminate will fail for other users' sessions.\n")
                + (statements ? "✓ pg_stat_statements is installed (Top SQL)." : "• pg_stat_statements is not installed (Top SQL will say how to enable it).")
        }
    }
}

extension SqlOrder: Hashable {}

#if DEBUG
extension PostgresDirect {
    /// Test helper (debug builds only): run raw statements on a fresh connection, then keep it open for `holdSeconds`.
    static func _run(_ db: DirectDatabase, password: String, sql: [String], holdSeconds: Double = 0) async throws {
        try await withConnection(db, password: password) { conn in
            for statement in sql { _ = try await rows(conn, statement) }
            if holdSeconds > 0 { try await Task.sleep(nanoseconds: UInt64(holdSeconds * 1e9)) }
        }
    }
}
#endif

/// Extension versions are dotted numbers ("1.10" is newer than "1.9").
enum PGExtensionVersion {
    static func parts(_ v: String) -> [Int] { v.split(separator: ".").map { Int($0) ?? 0 } }
    static func isOlder(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0 ..< max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p < q }
        }
        return false
    }
}
