import Foundation

// Swift port of the Oracle row mapping in backend/app/db/oracle.py (sessions_from_rows, statements_from_rows).

enum OracleMapping {
    struct SessionRow: Decodable {
        let sid: Int; let serial: Int; let username: String?; let status: String?; let machine: String?; let program: String?
        let event: String?; let waitClass: String?; let lastCallEt: Double?; let sqlText: String?
        let blockingSession: Int?; let blockingSerial: Int?
    }

    struct TopRow: Decodable {
        let sqlId: String; let sqlText: String?; let executions: Double?; let elapsedTime: Double?; let cpuTime: Double?
        let bufferGets: Double?; let diskReads: Double?; let rowsProcessed: Double?; let elapsedShare: Double?
    }

    static func sessions(_ rows: [SessionRow]) -> [DBSession] {
        let sessions = rows.map { r -> DBSession in
            var blockedBy: [String] = []
            if let bs = r.blockingSession, let serial = r.blockingSerial { blockedBy.append("\(bs),\(serial)") }
            return DBSession(
                id: "\(r.sid),\(r.serial)", user: r.username, database: nil, application: r.program, client: r.machine,
                state: (r.status ?? "").lowercased(), waitEvent: r.waitClass != "Idle" ? r.event : nil,
                durationSeconds: r.lastCallEt ?? 0, query: (r.sqlText?.isEmpty ?? true) ? nil : r.sqlText,
                blockedBy: blockedBy, blocking: [])
        }
        return Analysis.linkBlockers(sessions)
    }

    static func statements(_ rows: [TopRow], blockSize: Int64, schemas: [String: String]) -> [StatementStat] {
        rows.map { r in
            let execs = Int64(r.executions ?? 0)
            let totalMs = (r.elapsedTime ?? 0) / 1000
            let gets = Int64(r.bufferGets ?? 0), reads = Int64(r.diskReads ?? 0), rowsN = Int64(r.rowsProcessed ?? 0)
            return StatementStat(
                queryid: r.sqlId, user: schemas[r.sqlId], database: nil, query: r.sqlText ?? "", calls: execs,
                totalMs: totalMs, meanMs: execs > 0 ? totalMs / Double(execs) : totalMs, maxMs: nil, stddevMs: nil,
                cpuMs: (r.cpuTime ?? 0) / 1000, rows: rowsN, rowsPerCall: execs > 0 ? Double(rowsN) / Double(execs) : 0,
                pctOfTotalTime: (r.elapsedShare ?? 0) * 100,
                // classic per-statement buffer cache hit ratio; direct reads can make reads exceed gets, so clamp
                cacheHitPct: gets == 0 ? nil : max(0, min(100, 100 * (1 - Double(reads) / Double(gets)))),
                sharedReadBytes: reads * blockSize, logicalReads: gets, tempBytes: nil, walBytes: nil)
        }
    }
}
