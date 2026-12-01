import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import OracleNIO

/// Oracle straight from the phone (OracleNIO speaks Oracle's wire protocol in pure Swift: no OCI client needed). The SQL matches
/// backend/app/db/oracle.py, the row mapping is the Swift port. Single instance: v$ views, not gv$.
enum OracleDirect {
    static let logger: Logger = {
        var l = Logger(label: "mobiledba.ora")
        l.logLevel = .critical
        return l
    }()

    static func tls(_ mode: TLSMode) throws -> OracleConnection.Configuration.TLS {
        switch mode {
        case .off: return .disable
        case .on: return .require(try NIOSSLContext(configuration: .makeClientConfiguration()))
        case .onUnverified:
            var c = TLSConfiguration.makeClientConfiguration()
            c.certificateVerification = .none
            return .require(try NIOSSLContext(configuration: c))
        }
    }

    static func withConnection<T>(_ db: DirectDatabase, password: String, _ body: (OracleConnection) async throws -> T) async throws -> T {
        var config = OracleConnection.Configuration(host: db.host, port: db.port,
                                                    service: db.oracleUsesSID ? .sid(db.database) : .serviceName(db.database),
                                                    username: db.username, password: password)
        config.tls = try tls(db.tls)
        config.mode = db.oracleRole.mode  // AS SYSDBA / AS SYSOPER when chosen
        config.options.connectTimeout = .seconds(8)
        let conn = try await OracleConnection.connect(configuration: config, id: 1, logger: logger)
        do {
            let result = try await body(conn)
            try? await conn.close()
            return result
        } catch {
            try? await conn.close()
            throw error
        }
    }

    static func rows(_ conn: OracleConnection, _ sql: String) async throws -> [OracleRandomAccessRow] {
        var out: [OracleRandomAccessRow] = []
        for try await row in try await conn.execute(OracleStatement(unsafeSQL: sql), logger: logger) { out.append(row.makeRandomAccess()) }
        return out
    }

    /// ORA-00942 (no such view / no access) and ORA-01031 (insufficient privileges): a setup problem, not a failure.
    static func isMissingPrivilege(_ error: Error) -> Bool {
        guard let e = error as? OracleSQLError, let number = e.serverInfo?.number else { return false }
        return number == 942 || number == 1031
    }

    #if DEBUG
    /// Test helper (debug builds only): run raw statements on a fresh connection, then keep it open for `holdSeconds`.
    static func _run(_ db: DirectDatabase, password: String, sql: [String], holdSeconds: Double = 0) async throws {
        try await withConnection(db, password: password) { conn in
            for statement in sql { _ = try await rows(conn, statement) }
            if holdSeconds > 0 { try await Task.sleep(nanoseconds: UInt64(holdSeconds * 1e9)) }
        }
    }
    #endif

    // MARK: sessions

    static let sessionsSQL = """
    SELECT s.sid AS SID, s.serial# AS SERIAL, s.username AS USERNAME, s.status AS STATUS, s.machine AS MACHINE, s.program AS PROGRAM,
           s.event AS EVENT, s.wait_class AS WAIT_CLASS, s.last_call_et AS LAST_CALL_ET, q.sql_text AS SQL_TEXT,
           s.blocking_session AS BLOCKING_SESSION, b.serial# AS BLOCKING_SERIAL
      FROM v$session s
      LEFT JOIN v$sql q ON q.sql_id = s.sql_id AND q.child_number = s.sql_child_number
      LEFT JOIN v$session b ON b.sid = s.blocking_session
     WHERE s.type = 'USER' AND s.sid <> SYS_CONTEXT('USERENV', 'SID')
    """

    static func sessions(_ db: DirectDatabase, password: String) async throws -> [DBSession] {
        try await withConnection(db, password: password) { conn in
            let mapped = try await rows(conn, sessionsSQL).map { r in
                OracleMapping.SessionRow(
                    sid: try r["SID"].decode(Int.self), serial: try r["SERIAL"].decode(Int.self), username: try r["USERNAME"].decode(String?.self),
                    status: try r["STATUS"].decode(String?.self), machine: try r["MACHINE"].decode(String?.self),
                    program: try r["PROGRAM"].decode(String?.self), event: try r["EVENT"].decode(String?.self),
                    waitClass: try r["WAIT_CLASS"].decode(String?.self), lastCallEt: try r["LAST_CALL_ET"].decode(Double?.self),
                    sqlText: try r["SQL_TEXT"].decode(String?.self), blockingSession: try r["BLOCKING_SESSION"].decode(Int?.self),
                    blockingSerial: try r["BLOCKING_SERIAL"].decode(Int?.self))
            }
            return OracleMapping.sessions(mapped)
        }
    }

    // MARK: top SQL (v$sqlstats)

    static let orderExpr: [SqlOrder: String] = [
        .totalTime: "s.elapsed_time", .meanTime: "(s.elapsed_time / NULLIF(s.executions, 0))", .calls: "s.executions",
        .rows: "s.rows_processed", .reads: "s.disk_reads", .gets: "s.buffer_gets", .cpu: "s.cpu_time",
    ]
    static let systemSchemas = ["SYS", "SYSTEM", "DBSNMP", "SYSMAN", "OUTLN", "XDB", "WMSYS", "CTXSYS", "MDSYS", "ORDSYS", "ORACLE_OCM",
                                "APPQOSSYS", "AUDSYS", "LBACSYS", "DVSYS", "OJVMSYS", "GSMADMIN_INTERNAL"]
    static let monitoringRegex = #"(v\$session|v\$sqlstats|v\$sqlarea|v\$sql_|v\$parameter|v\$instance|v\$version|dba_users|all_procedures|dbms_lock)"#
    static let grantHint = "The database user cannot read v$sqlstats / v$sqlarea. Grant it: GRANT SELECT ON sys.v_$sqlstats TO <user>; GRANT SELECT ON sys.v_$sqlarea TO <user>; (or GRANT SELECT_CATALOG_ROLE TO <user>;)."

    static func topSql(_ db: DirectDatabase, password: String, order: SqlOrder, limit: Int, minCalls: Int = 1,
                       includeMonitoring: Bool = false) async throws -> TopSql {
        guard let expr = orderExpr[order] else { throw BackendError.unsupported("Ordering by \(order.label) is not available for Oracle.") }
        guard (1 ... 100).contains(limit), minCalls >= 1 else { throw BackendError.invalid("bad limit or min calls") }
        let unavailable = TopSql(source: "v$sqlstats", available: false, reason: grantHint, orderBy: order.rawValue, statsSinceSeconds: nil,
                                 evicted: nil, limitedVisibility: false, statements: [])
        let schemaList = systemSchemas.map { "'\($0)'" }.joined(separator: ", ")
        let sql = """
        WITH s AS (SELECT sql_id, sql_text, executions, elapsed_time, cpu_time, buffer_gets, disk_reads, rows_processed,
                          RATIO_TO_REPORT(elapsed_time) OVER () AS elapsed_share FROM v$sqlstats)
        SELECT s.sql_id AS SQL_ID, s.sql_text AS SQL_TEXT, s.executions AS EXECUTIONS, s.elapsed_time AS ELAPSED_TIME, s.cpu_time AS CPU_TIME,
               s.buffer_gets AS BUFFER_GETS, s.disk_reads AS DISK_READS, s.rows_processed AS ROWS_PROCESSED, s.elapsed_share AS ELAPSED_SHARE
          FROM s
         WHERE s.executions >= \(minCalls)
           AND (\(includeMonitoring ? 1 : 0) = 1 OR (NOT REGEXP_LIKE(s.sql_text, '\(monitoringRegex)', 'i')
                AND s.sql_id NOT IN (SELECT sql_id FROM v$sqlarea WHERE parsing_schema_name IN (\(schemaList)))))
         ORDER BY \(expr) DESC NULLS LAST, s.sql_id FETCH FIRST \(limit) ROWS ONLY
        """
        return try await withConnection(db, password: password) { conn in
            let result: [OracleMapping.TopRow]
            do {
                result = try await rows(conn, sql).map { r in
                    OracleMapping.TopRow(sqlId: try r["SQL_ID"].decode(String.self), sqlText: try r["SQL_TEXT"].decode(String?.self),
                                         executions: try r["EXECUTIONS"].decode(Double?.self), elapsedTime: try r["ELAPSED_TIME"].decode(Double?.self),
                                         cpuTime: try r["CPU_TIME"].decode(Double?.self), bufferGets: try r["BUFFER_GETS"].decode(Double?.self),
                                         diskReads: try r["DISK_READS"].decode(Double?.self), rowsProcessed: try r["ROWS_PROCESSED"].decode(Double?.self),
                                         elapsedShare: try r["ELAPSED_SHARE"].decode(Double?.self))
                }
            } catch {
                if isMissingPrivilege(error) { return unavailable }
                throw error
            }
            var blockSize: Int64 = 8192  // best effort: a missing grant here only costs the block size
            if let r = try? await rows(conn, "SELECT TO_NUMBER(value) AS V FROM v$parameter WHERE name = 'db_block_size'").first,
               let v = try? r["V"].decode(Int64?.self) { blockSize = v }
            var schemas: [String: String] = [:]
            let ids = result.map(\.sqlId).filter { $0.allSatisfy { $0.isLetter || $0.isNumber } }  // sql_ids are alphanumeric; anything else is skipped
            if !ids.isEmpty {  // one scan of v$sqlarea for just the rows we return
                let list = ids.map { "'\($0)'" }.joined(separator: ", ")
                for r in try await rows(conn, "SELECT sql_id AS SQL_ID, MIN(parsing_schema_name) AS SCHEMA_NAME FROM v$sqlarea WHERE sql_id IN (\(list)) GROUP BY sql_id") {
                    if let name = try r["SCHEMA_NAME"].decode(String?.self) { schemas[try r["SQL_ID"].decode(String.self)] = name }
                }
            }
            return TopSql(source: "v$sqlstats", available: true, reason: nil, orderBy: order.rawValue, statsSinceSeconds: nil, evicted: nil,
                          limitedVisibility: false, statements: OracleMapping.statements(result, blockSize: blockSize, schemas: schemas))
        }
    }

    // MARK: kill, test

    static func kill(_ db: DirectDatabase, password: String, sessionID: String) async throws -> String {
        let parts = sessionID.split(separator: ",")
        guard parts.count == 2, let sid = Int(parts[0]), let serial = Int(parts[1]) else { throw BackendError.invalid("bad session id") }
        let statement = "ALTER SYSTEM KILL SESSION '\(sid),\(serial)' IMMEDIATE"  // integers only: safe to inline in DDL
        return try await withConnection(db, password: password) { conn in
            _ = try await rows(conn, statement)
            return statement
        }
    }

    static func test(_ db: DirectDatabase, password: String) async throws -> String {
        try await withConnection(db, password: password) { conn in
            let me = try await rows(conn, "SELECT SYS_CONTEXT('USERENV','SESSION_USER') AS U, SYS_CONTEXT('USERENV','DB_NAME') AS D FROM dual").first!
            let who = try me["U"].decode(String.self), name = try me["D"].decode(String.self)
            var version = ""
            if let r = try? await rows(conn, "SELECT version AS V FROM v$instance").first, let v = try? r["V"].decode(String.self) { version = " \(v)" }
            func can(_ sql: String) async -> Bool { (try? await rows(conn, sql)) != nil }
            let sessions = await can("SELECT COUNT(*) AS N FROM v$session WHERE 1 = 0")
            let stats = await can("SELECT COUNT(*) AS N FROM v$sqlstats WHERE 1 = 0")
            let kill = (try? await rows(conn, "SELECT COUNT(*) AS N FROM session_privs WHERE privilege = 'ALTER SYSTEM'").first?["N"].decode(Int.self)) ?? 0 > 0
            let space = await can("SELECT COUNT(*) AS N FROM dba_data_files WHERE 1 = 0")
            let alertLog = await can("SELECT COUNT(*) AS N FROM v$diag_alert_ext WHERE 1 = 0")
            let storage = (try? await rows(conn, "SELECT COUNT(*) AS N FROM session_privs WHERE privilege IN ('ALTER DATABASE', 'ALTER TABLESPACE')").first?["N"].decode(Int.self)) ?? 0 > 0
            let role = db.oracleRole == .normal ? "" : " AS \(db.oracleRole.label)"
            return "Connected to Oracle\(version) (database \(name)) as \(who)\(role).\n"
                + (sessions ? "✓ v$session: sessions, blocking and the lock tree.\n" : "• Cannot read v$session: grant SELECT on sys.v_$session (and v_$sql).\n")
                + (stats ? "✓ v$sqlstats: Top SQL.\n" : "• Cannot read v$sqlstats: Top SQL will show the grant to run.\n")
                + (space ? "✓ DBA views: tablespace usage.\n" : "• Cannot read the DBA views: grant SELECT_CATALOG_ROLE for the Tablespaces screen.\n")
                + (alertLog ? "✓ Alert log (v$diag_alert_ext).\n" : "• Cannot read the alert log: GRANT SELECT ON sys.v_$diag_alert_ext (SELECT_CATALOG_ROLE does not include it).\n")
                + (storage ? "✓ ALTER DATABASE / ALTER TABLESPACE: can resize and add datafiles.\n" : "• No ALTER DATABASE / ALTER TABLESPACE privilege: resizing or adding a datafile will fail.\n")
                + (kill ? "✓ ALTER SYSTEM: can kill sessions." : "• No ALTER SYSTEM privilege: killing a session will fail.")
        }
    }
}
