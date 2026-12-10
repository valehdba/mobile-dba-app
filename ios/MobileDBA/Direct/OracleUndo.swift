import Foundation
import OracleNIO

// F84: undo (rollback segment) usage per session for Oracle. Every open transaction holds undo blocks in a rollback segment until it commits or rolls back;
// this lists them by size with the session id, so "who is filling the undo tablespace" and "what is that long transaction" have an answer. Read-only.

struct UndoSession: Equatable, Identifiable, Sendable {
    let sid: Int
    let serial: Int
    let username: String?
    let sessionStatus: String        // ACTIVE, INACTIVE ...
    let program: String?
    let machine: String?
    let sqlID: String?
    let rollbackSegment: String      // _SYSSMU12_3875498420$ for automatic undo management
    let usedBlocks: Int64
    let usedRecords: Int64
    let ageSeconds: Double           // since the transaction began
    let blockSize: Int64
    /// The id every other Oracle screen uses for a session: "sid,serial".
    var id: String { "\(sid),\(serial)" }
    var bytes: Int64 { usedBlocks * blockSize }
    var isIdle: Bool { sessionStatus.uppercased() != "ACTIVE" }
}

enum UndoRules {
    struct Thresholds: Sendable {
        var warnBytes: Int64 = 1_073_741_824          // 1 GiB of undo held by one transaction
        var criticalBytes: Int64 = 10 * 1_073_741_824
        var idleSeconds = 3600.0                       // an idle session holding a transaction this long
    }

    /// Biggest first; the session id breaks ties so the order is stable between refreshes.
    static func ranked(_ sessions: [UndoSession]) -> [UndoSession] {
        sessions.sorted { ($0.bytes, $1.sid) > ($1.bytes, $0.sid) }
    }

    static func totalBytes(_ sessions: [UndoSession]) -> Int64 { sessions.reduce(0) { $0 + $1.bytes } }

    /// Undo held per rollback segment, biggest first.
    static func bySegment(_ sessions: [UndoSession]) -> [(segment: String, bytes: Int64, sessions: Int)] {
        Dictionary(grouping: sessions, by: \.rollbackSegment)
            .map { (segment: $0.key, bytes: totalBytes($0.value), sessions: $0.value.count) }
            .sorted { ($0.bytes, $1.segment) > ($1.bytes, $0.segment) }
    }

    static func who(_ s: UndoSession) -> String { "Session \(s.id)" + (s.username.map { " (\($0))" } ?? "") }

    static func assess(_ sessions: [UndoSession], _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for s in ranked(sessions) {
            if s.bytes >= t.criticalBytes {
                out.append(HealthIssue(severity: .critical, text: "\(who(s)) holds \(formatBytes(s.bytes)) of undo. If it is rolled back, that takes about as long as it ran, and the undo tablespace may run out."))
            } else if s.bytes >= t.warnBytes {
                out.append(HealthIssue(severity: .warning, text: "\(who(s)) holds \(formatBytes(s.bytes)) of undo."))
            }
            if s.isIdle, s.ageSeconds >= t.idleSeconds {
                out.append(HealthIssue(severity: .warning, text: "\(who(s)) is idle with a transaction open for \(OracleHealth.duration(s.ageSeconds)): its undo cannot be reused and its locks stay."))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension OracleDirect {
    /// Sessions with an open transaction and the undo it holds. v$transaction joined to v$session by the transaction address; the rollback segment name comes from v$rollname.
    static let undoSQL = """
    SELECT s.sid AS SID, s.serial# AS SERIAL, s.username AS USERNAME, s.status AS STATUS, s.program AS PROGRAM, s.machine AS MACHINE, s.sql_id AS SQL_ID,
           NVL(r.name, 'USN ' || t.xidusn) AS RBS, t.used_ublk AS UBLK, t.used_urec AS UREC, NVL((SYSDATE - t.start_date) * 86400, 0) AS AGE_SECONDS,
           (SELECT TO_NUMBER(value) FROM v$parameter WHERE name = 'db_block_size') AS BLOCK_SIZE
      FROM v$transaction t
      JOIN v$session s ON s.taddr = t.addr
      LEFT JOIN v$rollname r ON r.usn = t.xidusn
     ORDER BY t.used_ublk DESC, s.sid
     FETCH FIRST 100 ROWS ONLY
    """

    static func undoUsage(_ db: DirectDatabase, password: String) async throws -> [UndoSession] {
        do {
            return try await withConnection(db, password: password) { conn in
                try await rows(conn, undoSQL).map(undoSession(from:))
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid("This Oracle user cannot read v$transaction, v$session or v$rollname. Grant them: GRANT SELECT_CATALOG_ROLE TO <user>;")
        }
    }

    static func undoSession(from r: OracleRandomAccessRow) throws -> UndoSession {
        UndoSession(sid: try r["SID"].decode(Int.self), serial: try r["SERIAL"].decode(Int.self), username: try r["USERNAME"].decode(String?.self),
                    sessionStatus: try r["STATUS"].decode(String.self), program: try r["PROGRAM"].decode(String?.self), machine: try r["MACHINE"].decode(String?.self),
                    sqlID: try r["SQL_ID"].decode(String?.self), rollbackSegment: try r["RBS"].decode(String.self),
                    usedBlocks: try r["UBLK"].decode(Int64.self), usedRecords: try r["UREC"].decode(Int64.self),
                    ageSeconds: try r["AGE_SECONDS"].decode(Double.self), blockSize: (try r["BLOCK_SIZE"].decode(Int64?.self)) ?? 8192)
    }
}
