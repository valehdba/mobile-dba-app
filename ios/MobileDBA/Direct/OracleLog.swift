import Foundation
import OracleNIO

/// Oracle's alert log through `v$diag_alert_ext`: every message, in order of `record_id`. The cursor is the last record seen, so following is
/// "everything after it". Times are fetched as ISO text because the driver misreads fractions of a second.
extension OracleDirect {
    static let alertLogGrantHint = "This Oracle user cannot read the alert log. SELECT_CATALOG_ROLE does not include it: GRANT SELECT ON sys.v_$diag_alert_ext TO <user>;"
    static let alertLogFile = LogFile(id: "alert", title: "Alert log", size: nil, modified: nil)

    private static let columns = """
    record_id AS ID, TO_CHAR(originating_timestamp AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.FF3"Z"') AS TS, SUBSTR(message_text, 1, 3000) AS TEXT
    """

    private static func entries(_ rows: [OracleRandomAccessRow]) throws -> (entries: [LogEntry], lastID: Int64?) {
        var last: Int64?
        let list = try rows.map { r -> LogEntry in
            let id = try r["ID"].decode(Int64.self)
            last = max(last ?? id, id)
            return LogEntry(time: AlertEntry.parseTime(try r["TS"].decode(String?.self)),
                            text: try r["TEXT"].decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (list, last)
    }

    static func logTail(_ db: DirectDatabase, password: String, lines: Int) async throws -> LogChunk {
        guard (1 ... 2000).contains(lines) else { throw BackendError.invalid("lines must be between 1 and 2000") }   // an int: safe to inline
        do {
            return try await withConnection(db, password: password) { conn in
                let r = try await rows(conn, "SELECT \(columns) FROM v$diag_alert_ext ORDER BY record_id DESC FETCH FIRST \(lines) ROWS ONLY")
                let (newestFirst, last) = try entries(r)
                return LogChunk(entries: newestFirst.reversed(), cursor: .record(last ?? 0))
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid(alertLogGrantHint)
        }
    }

    static func logFollow(_ db: DirectDatabase, password: String, after: Int64) async throws -> LogChunk {
        do {
            return try await withConnection(db, password: password) { conn in
                let statement: OracleStatement = "SELECT \(unescaped: columns) FROM v$diag_alert_ext WHERE record_id > \(Int(after)) ORDER BY record_id FETCH FIRST 500 ROWS ONLY"
                var r: [OracleRandomAccessRow] = []
                for try await row in try await conn.execute(statement, logger: logger) { r.append(row.makeRandomAccess()) }
                let (list, last) = try entries(r)
                return LogChunk(entries: list, cursor: .record(max(after, last ?? after)))
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid(alertLogGrantHint)
        }
    }

    /// Server-side, case-insensitive, plain-text search (INSTR, not LIKE, so % and _ are just characters), newest first.
    static func logSearch(_ db: DirectDatabase, password: String, query: String, limit: Int) async throws -> LogSearchResult {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, q.count <= 200, (1 ... 1000).contains(limit) else { throw BackendError.invalid("Type 1 to 200 characters to search for.") }
        do {
            return try await withConnection(db, password: password) { conn in
                let statement: OracleStatement = """
                SELECT \(unescaped: columns) FROM v$diag_alert_ext WHERE INSTR(UPPER(message_text), UPPER(\(q))) > 0
                ORDER BY record_id DESC FETCH FIRST \(limit + 1) ROWS ONLY
                """
                var r: [OracleRandomAccessRow] = []
                for try await row in try await conn.execute(statement, logger: logger) { r.append(row.makeRandomAccess()) }
                let (list, _) = try entries(r)
                return LogSearchResult(matches: Array(list.prefix(limit)), scannedBytes: nil, reachedStart: list.count <= limit, limitHit: list.count > limit)
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid(alertLogGrantHint)
        }
    }
}
