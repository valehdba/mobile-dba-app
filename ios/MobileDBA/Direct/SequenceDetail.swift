import Foundation
import PostgresNIO

// F57: every sequence of the database and how close each is to running out. The usual way an id runs out is not the sequence but the COLUMN it feeds: an
// integer column fed by a bigint sequence (or an integer sequence that was never widened) fails at 2,147,483,647 however big the sequence could grow. So the
// distance is measured against the smaller of the sequence's own maximum and the maximum of the column it belongs to. Read-only: the statements that widen
// a column are shown to copy, never run (they rewrite the table and lock it).

struct PGSequenceDetail: Identifiable, Equatable, Sendable {
    let schema: String
    let name: String
    let dataType: String            // smallint, integer, bigint (the sequence's own)
    let lastValue: Int64?           // nil: never used, or this user may not read it
    let minValue: Int64
    let maxValue: Int64
    let increment: Int64
    let cycle: Bool
    let ownerTable: String?         // schema.table of the column that uses it
    let ownerColumn: String?
    let columnType: String?         // format_type of that column
    let identity: Bool
    var id: String { "\(schema).\(name)" }

    /// The largest value the column can hold, when the sequence feeds a column of a smaller type.
    var columnMax: Int64? {
        switch (columnType ?? "").lowercased() {
        case "smallint": return 32_767
        case "integer": return 2_147_483_647
        default: return nil
        }
    }
    var effectiveMax: Int64 { min(maxValue, columnMax ?? maxValue) }
    /// 0...1 of the way from the start to the effective end (a descending sequence counts the other way).
    var fraction: Double? {
        guard let last = lastValue, !cycle else { return nil }
        if increment > 0 {
            let span = Double(effectiveMax) - Double(minValue)
            return span > 0 ? min(1, max(0, (Double(last) - Double(minValue)) / span)) : nil
        }
        let span = Double(maxValue) - Double(minValue)
        return span > 0 ? min(1, max(0, (Double(maxValue) - Double(last)) / span)) : nil
    }
    /// The column is smaller than the sequence: the sequence will hand out values the column cannot hold.
    var columnSmallerThanSequence: Bool { columnMax.map { $0 < maxValue } ?? false }
    var qualified: String { "\(RoleAdmin.quoteIdent(schema)).\(RoleAdmin.quoteIdent(name))" }
    var ownerQualified: String? { ownerTable.map { t in t.split(separator: ".", maxSplits: 1).map { RoleAdmin.quoteIdent(String($0)) }.joined(separator: ".") } }
}

struct SequenceFinding: Identifiable, Equatable, Sendable {
    let severity: Severity
    let text: String
    let sequence: String
    let statements: [String]        // to copy, never run
    var id: String { sequence }
}

enum SequenceRules {
    static func findings(_ seqs: [PGSequenceDetail], limits: AlertLimits = .standard) -> [SequenceFinding] {
        let l = limits.clamped
        var out: [SequenceFinding] = []
        for s in seqs {
            guard let f = s.fraction else { continue }
            let pct = Int((f * 100).rounded(.down))
            guard pct >= l.sequenceWarn else { continue }
            let left = Int64(max(0, s.increment > 0 ? Double(s.effectiveMax) - Double(s.lastValue ?? 0) : Double(s.lastValue ?? 0) - Double(s.minValue)))
            var text = "\(s.id) is \(pct) % used (\(left.formatted()) values left"
            if let col = s.ownerColumn, let t = s.ownerTable, s.columnMax != nil, s.columnMax! < s.maxValue { text += ", because the column \(t).\(col) is \(s.columnType ?? "smaller")" }
            text += ")."
            var statements: [String] = []
            if let table = s.ownerQualified, let col = s.ownerColumn, let ct = s.columnType, ["integer", "smallint"].contains(ct) {
                if s.dataType != "bigint" { statements.append("ALTER SEQUENCE \(s.qualified) AS bigint;") }
                statements.append("ALTER TABLE \(table) ALTER COLUMN \(RoleAdmin.quoteIdent(col)) TYPE bigint;")
                text += " Widening the column to bigint rewrites the table and locks it: plan a window, and change the columns that reference it too."
            } else if s.dataType != "bigint" && s.ownerColumn == nil {
                statements.append("ALTER SEQUENCE \(s.qualified) AS bigint;")
                text += " Not tied to a column here: widen it only if everything that uses it holds bigint."
            }
            out.append(SequenceFinding(severity: pct >= l.sequenceCritical ? .critical : .warning, text: text, sequence: s.id, statements: statements))
        }
        // a column smaller than its sequence is a trap even before it is close
        for s in seqs where s.columnSmallerThanSequence && s.dataType == "bigint" && !out.contains(where: { $0.sequence == s.id }) {
            out.append(SequenceFinding(severity: .warning, text: "\(s.id) can hand out bigint values but \(s.ownerTable ?? "its table").\(s.ownerColumn ?? "column") is \(s.columnType ?? "smaller"): inserts will fail at \(s.columnMax!.formatted()).",
                                       sequence: s.id, statements: s.ownerQualified.map { ["ALTER TABLE \($0) ALTER COLUMN \(RoleAdmin.quoteIdent(s.ownerColumn ?? "")) TYPE bigint;"] } ?? []))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static let sequenceDetailSQL = """
    SELECT s.schemaname::text AS schema, s.sequencename::text AS name, s.data_type::text AS dtype, s.last_value::int8 AS last, s.min_value::int8 AS minv, s.max_value::int8 AS maxv,
           s.increment_by::int8 AS inc, s.cycle,
           oc.nspname || '.' || ot.relname AS owner_table, oa.attname::text AS owner_col, format_type(oa.atttypid, oa.atttypmod) AS col_type, coalesce(oa.attidentity <> '', false) AS ident
      FROM pg_sequences s
      JOIN pg_class c ON c.relname = s.sequencename AND c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = s.schemaname)
      LEFT JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i') AND d.refobjsubid > 0
      LEFT JOIN pg_class ot ON ot.oid = d.refobjid LEFT JOIN pg_namespace oc ON oc.oid = ot.relnamespace
      LEFT JOIN pg_attribute oa ON oa.attrelid = d.refobjid AND oa.attnum = d.refobjsubid
     WHERE s.schemaname NOT IN ('pg_catalog', 'information_schema')
     ORDER BY 1, 2 LIMIT 2000
    """

    static func sequenceDetails(_ db: DirectDatabase, password: String) async throws -> [PGSequenceDetail] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, sequenceDetailSQL).compactMap { r in
                guard let s = try? r["schema"].decode(String.self), let n = try? r["name"].decode(String.self) else { return nil }
                return PGSequenceDetail(schema: s, name: n, dataType: (try? r["dtype"].decode(String.self)) ?? "bigint", lastValue: (try? r["last"].decode(Int64?.self)) ?? nil,
                                        minValue: (try? r["minv"].decode(Int64.self)) ?? 1, maxValue: (try? r["maxv"].decode(Int64.self)) ?? Int64.max, increment: (try? r["inc"].decode(Int64.self)) ?? 1,
                                        cycle: (try? r["cycle"].decode(Bool.self)) ?? false, ownerTable: (try? r["owner_table"].decode(String?.self)) ?? nil,
                                        ownerColumn: (try? r["owner_col"].decode(String?.self)) ?? nil, columnType: (try? r["col_type"].decode(String?.self)) ?? nil,
                                        identity: (try? r["ident"].decode(Bool?.self)) ?? false ?? false)
            }
        }
    }
}
