import Foundation
import OracleNIO

/// Read-only Oracle health queries. The instance row is required; every other part of the overview is optional, so a user with fewer
/// privileges still sees what it can read.
extension OracleDirect {
    static let healthGrantHint = "This Oracle user cannot read v$instance / v$database. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;"

    static let instanceSQL = """
    SELECT i.instance_name AS INSTANCE_NAME, i.version AS VERSION, i.host_name AS HOST_NAME, i.status AS STATUS,
           (SYSDATE - i.startup_time) * 86400 AS UPTIME_SECONDS,
           d.name AS DB_NAME, d.open_mode AS OPEN_MODE, d.database_role AS DB_ROLE, d.log_mode AS LOG_MODE
      FROM v$instance i CROSS JOIN v$database d
    """

    /// `full: false` skips the two dictionary scans (invalid objects, problem accounts), which can be slow on a big database: the status dot uses that.
    static func health(_ db: DirectDatabase, password: String, full: Bool = true) async throws -> InstanceHealth {
        do {
            return try await withConnection(db, password: password) { conn in
                let row = try await rows(conn, instanceSQL).first
                guard let r = row else { throw BackendError.invalid("The database returned no instance row.") }

                func limits() async -> [String: LimitUsage] {
                    var out: [String: LimitUsage] = [:]
                    let sql = "SELECT resource_name AS NAME, current_utilization AS CUR, max_utilization AS PEAK, TRIM(limit_value) AS LIM FROM v$resource_limit WHERE resource_name IN ('processes', 'sessions')"
                    for r in (try? await rows(conn, sql)) ?? [] {
                        guard let name = try? r["NAME"].decode(String.self) else { continue }
                        let lim = (try? r["LIM"].decode(String?.self)) ?? nil
                        out[name] = LimitUsage(name: name, current: (try? r["CUR"].decode(Int.self)) ?? 0, peak: (try? r["PEAK"].decode(Int.self)) ?? 0,
                                               limit: lim.flatMap { Int($0) })   // "UNLIMITED" -> nil
                    }
                    if out.isEmpty {  // a pluggable database: v$resource_limit is empty, the instance limits are in the parameters
                        func param(_ name: String) async -> Int? {
                            guard let v = try? await rows(conn, "SELECT value AS V FROM v$parameter WHERE name = '\(name)'").first?["V"].decode(String.self) else { return nil }
                            return Int(v)
                        }
                        let sessions = try? await rows(conn, "SELECT COUNT(*) AS N FROM v$session WHERE type = 'USER'").first?["N"].decode(Int.self)
                        let processes = try? await rows(conn, "SELECT COUNT(*) AS N FROM v$process").first?["N"].decode(Int.self)
                        if let n = sessions { out["sessions"] = LimitUsage(name: "sessions", current: n, peak: nil, limit: await param("sessions"), counted: true) }
                        if let n = processes { out["processes"] = LimitUsage(name: "processes", current: n, peak: nil, limit: await param("processes"), counted: true) }
                    }
                    return out
                }
                func recoveryArea() async -> RecoveryArea? {
                    let sql = "SELECT name AS NAME, space_limit AS LIM, space_used AS USED, space_reclaimable AS RECL, number_of_files AS FILES FROM v$recovery_file_dest"
                    guard let r = (try? await rows(conn, sql))?.first, let name = try? r["NAME"].decode(String.self) else { return nil }
                    return RecoveryArea(name: name, limitBytes: (try? r["LIM"].decode(Int64.self)) ?? 0, usedBytes: (try? r["USED"].decode(Int64.self)) ?? 0,
                                        reclaimableBytes: (try? r["RECL"].decode(Int64.self)) ?? 0, files: (try? r["FILES"].decode(Int.self)) ?? 0)
                }
                func archiveErrors() async -> [String] {
                    let sql = "SELECT dest_name AS DEST, error AS ERR FROM v$archive_dest WHERE status = 'ERROR' AND error IS NOT NULL"
                    return ((try? await rows(conn, sql)) ?? []).compactMap { r in
                        guard let d = try? r["DEST"].decode(String.self), let e = try? r["ERR"].decode(String.self) else { return nil }
                        return "\(d): \(e.trimmingCharacters(in: .whitespacesAndNewlines))"
                    }
                }
                func count(_ sql: String) async -> Int? { try? await rows(conn, sql).first?["N"].decode(Int.self) }

                let lim = await limits()
                let backupRow = try? await rows(conn, """
                SELECT (SYSDATE - MAX(end_time)) * 86400 AS AGE FROM v$rman_backup_job_details WHERE status IN ('COMPLETED', 'COMPLETED WITH WARNINGS')
                """).first
                return InstanceHealth(
                    instanceName: try r["INSTANCE_NAME"].decode(String.self), version: try r["VERSION"].decode(String.self),
                    host: try r["HOST_NAME"].decode(String.self), status: try r["STATUS"].decode(String.self),
                    uptimeSeconds: try r["UPTIME_SECONDS"].decode(Double.self), databaseName: try r["DB_NAME"].decode(String.self),
                    openMode: try r["OPEN_MODE"].decode(String.self), role: try r["DB_ROLE"].decode(String.self), logMode: try r["LOG_MODE"].decode(String.self),
                    sessions: lim["sessions"], processes: lim["processes"], recoveryArea: await recoveryArea(),
                    invalidObjects: full ? await count("SELECT COUNT(*) AS N FROM dba_objects WHERE status = 'INVALID' AND oracle_maintained = 'N'") : nil,
                    problemAccounts: full ? await count("SELECT COUNT(*) AS N FROM dba_users WHERE oracle_maintained = 'N' AND (account_status <> 'OPEN' OR expiry_date < SYSDATE + 7)") : nil,
                    lastBackupAgeSeconds: (try? backupRow?["AGE"].decode(Double?.self)) ?? nil,
                    backupsReadable: backupRow != nil,
                    archiveErrors: await archiveErrors())
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.privilege(healthGrantHint)
        }
    }

    // MARK: alert log

    /// ORA-/TNS- messages and errors from the ADR alert log (v$diag_alert_ext, 11g+) in the last `hours`, newest first.
    static func alertLog(_ db: DirectDatabase, password: String, hours: Int) async throws -> AlertLog {
        guard (1 ... 24 * 31).contains(hours) else { throw BackendError.invalid("hours must be between 1 and 744") }  // an int: safe to inline
        do {
            return try await withConnection(db, password: password) { conn in
                let sql = """
                SELECT TO_CHAR(originating_timestamp AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.FF3"Z"') AS TS, SUBSTR(message_text, 1, 1500) AS TEXT
                  FROM v$diag_alert_ext
                 WHERE originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(\(hours), 'HOUR')
                   AND REGEXP_LIKE(message_text, '(ORA|TNS)-[0-9]+')
                 ORDER BY originating_timestamp DESC
                 FETCH FIRST 100 ROWS ONLY
                """
                var n = 0
                let entries = try await rows(conn, sql).map { r in
                    n += 1
                    return AlertEntry(id: n, time: AlertEntry.parseTime(try r["TS"].decode(String?.self)), text: try r["TEXT"].decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines))
                }
                let c = try? await rows(conn, "SELECT SYS_CONTEXT('USERENV', 'CON_NAME') AS NAME, TO_NUMBER(SYS_CONTEXT('USERENV', 'CON_ID')) AS ID FROM dual").first
                let conID = (try? c?["ID"].decode(Int.self)) ?? 0
                return AlertLog(entries: entries, container: ((try? c?["NAME"].decode(String.self)) ?? nil) ?? "", isPluggable: conID > 1)
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid("This Oracle user cannot read the alert log. SELECT_CATALOG_ROLE does not include it: GRANT SELECT ON sys.v_$diag_alert_ext TO <user>;")
        }
    }

    // MARK: RMAN

    static let backupJobsSQL = """
    SELECT session_key AS ID, status AS STATUS, input_type AS INPUT_TYPE, start_time AS START_TIME,
           NVL(elapsed_seconds, 0) AS ELAPSED, NVL(output_bytes, 0) AS OUT_BYTES
      FROM v$rman_backup_job_details ORDER BY start_time DESC FETCH FIRST 30 ROWS ONLY
    """

    static func backupJob(from r: OracleRandomAccessRow) throws -> BackupJob {
        BackupJob(id: try r["ID"].decode(Int.self), status: try r["STATUS"].decode(String.self), inputType: try r["INPUT_TYPE"].decode(String.self),
                  start: try r["START_TIME"].decode(Date?.self), elapsedSeconds: try r["ELAPSED"].decode(Double.self),
                  outputBytes: try r["OUT_BYTES"].decode(Int64.self))
    }

    static func backupJobs(_ db: DirectDatabase, password: String) async throws -> [BackupJob] {
        do {
            return try await withConnection(db, password: password) { conn in
                try await rows(conn, backupJobsSQL).map(backupJob(from:))
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid("This Oracle user cannot read v$rman_backup_job_details. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;")
        }
    }

    // MARK: long operations

    /// Operations Oracle is tracking that are still running (progress updated in the last 5 minutes): full scans, index builds, RMAN, ...
    static func longOperations(_ db: DirectDatabase, password: String) async throws -> [LongOperation] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, """
            SELECT sid AS SID, serial# AS SERIAL, username AS USERNAME, opname AS OPNAME, target AS TARGET, sofar AS SOFAR, totalwork AS TOTALWORK,
                   units AS UNITS, NVL(time_remaining, 0) AS REMAINING, NVL(elapsed_seconds, 0) AS ELAPSED, SUBSTR(message, 1, 300) AS MESSAGE
              FROM v$session_longops
             WHERE totalwork > 0 AND sofar <> totalwork AND last_update_time > SYSDATE - 5 / 1440
             ORDER BY time_remaining DESC
             FETCH FIRST 50 ROWS ONLY
            """).map { r in
                LongOperation(id: "\(try r["SID"].decode(Int.self)),\(try r["SERIAL"].decode(Int.self))", user: try r["USERNAME"].decode(String?.self),
                              operation: try r["OPNAME"].decode(String.self), target: try r["TARGET"].decode(String?.self),
                              done: try r["SOFAR"].decode(Int64.self), total: try r["TOTALWORK"].decode(Int64.self), units: try r["UNITS"].decode(String?.self),
                              remainingSeconds: try r["REMAINING"].decode(Double.self), elapsedSeconds: try r["ELAPSED"].decode(Double.self),
                              message: try r["MESSAGE"].decode(String?.self))
            }
        }
    }

    // MARK: accounts

    static func accountIssues(_ db: DirectDatabase, password: String) async throws -> [AccountIssue] {
        do {
            return try await withConnection(db, password: password) { conn in
                try await rows(conn, """
                SELECT username AS USERNAME, account_status AS STATUS, lock_date AS LOCK_DATE, expiry_date AS EXPIRY_DATE, profile AS PROFILE
                  FROM dba_users
                 WHERE oracle_maintained = 'N' AND (account_status <> 'OPEN' OR expiry_date < SYSDATE + 7)
                 ORDER BY username
                """).map { r in
                    AccountIssue(username: try r["USERNAME"].decode(String.self), status: try r["STATUS"].decode(String.self),
                                 lockDate: try r["LOCK_DATE"].decode(Date?.self), expiryDate: try r["EXPIRY_DATE"].decode(Date?.self),
                                 profile: try r["PROFILE"].decode(String.self))
                }
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid("This Oracle user cannot read dba_users. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;")
        }
    }

    // MARK: wait events

    /// One snapshot of the active user sessions: waiting ones by wait class and event, the rest as CPU (idle waits are left out).
    static let waitsSQL = """
    SELECT CASE WHEN state = 'WAITING' THEN wait_class ELSE 'CPU' END AS WAIT_TYPE,
           CASE WHEN state = 'WAITING' THEN event ELSE 'CPU' END AS WAIT_EVENT, COUNT(*) AS SESSIONS
      FROM v$session
     WHERE type = 'USER' AND status = 'ACTIVE' AND sid <> SYS_CONTEXT('USERENV', 'SID') AND NOT (state = 'WAITING' AND wait_class = 'Idle')
     GROUP BY CASE WHEN state = 'WAITING' THEN wait_class ELSE 'CPU' END, CASE WHEN state = 'WAITING' THEN event ELSE 'CPU' END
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
                    Analysis.WaitSample(waitType: try $0["WAIT_TYPE"].decode(String.self), waitEvent: try $0["WAIT_EVENT"].decode(String.self),
                                        sessions: try $0["SESSIONS"].decode(Int.self))
                })
            }
            return Analysis.summarizeWaits(taken, intervalMs: intervalMs, hints: Analysis.oracleWaitHints)
        }
    }
}
