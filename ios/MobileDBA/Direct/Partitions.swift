import Foundation
import PostgresNIO

// F54: partitioned tables and whether they are about to run out of partitions. A range-partitioned table by date fails inserts (or fills its DEFAULT
// partition) the day nobody has created the next partition. Read-only: the catalogs, plus one cheap "is there any row?" look at each DEFAULT partition.
// Sizes are the heap pages of each partition times the block size (no locks); row counts are the planner's estimates.

struct PGPartition: Identifiable, Equatable, Sendable {
    let name: String
    let bound: String                 // FOR VALUES FROM (...) TO (...), IN (...), WITH (MODULUS ..), or DEFAULT
    let estimatedRows: Int64?
    let approxBytes: Int64
    var id: String { name }
    var isDefault: Bool { bound.uppercased() == "DEFAULT" }
}

struct PGPartitionedTable: Identifiable, Equatable, Sendable {
    let schema: String
    let name: String
    let key: String                   // RANGE (created), LIST (region), HASH (id)
    let partitions: [PGPartition]
    let defaultHasRows: Bool?
    var id: String { "\(schema).\(name)" }
    var strategy: String { key.split(separator: " ").first.map(String.init)?.uppercased() ?? "?" }
}

enum PartitionRules {
    /// The upper end of a range bound as a date, when it is one: `FOR VALUES FROM ('2026-01-01') TO ('2026-02-01')` -> 2026-02-01.
    /// A bound that is a number, MAXVALUE or something else gives nil (it cannot be compared with today).
    static func upperDate(_ bound: String) -> Date? {
        guard let r = bound.range(of: " TO (") else { return nil }
        let rest = bound[r.upperBound...]
        guard let close = rest.lastIndex(of: ")") else { return nil }
        let inner = rest[rest.startIndex ..< close].trimmingCharacters(in: .whitespaces)
        guard inner.hasPrefix("'"), let end = inner.dropFirst().firstIndex(of: "'") else { return nil }
        return parseDate(String(inner[inner.index(after: inner.startIndex) ..< end]))
    }

    static func parseDate(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces)
        for (fmt, tz) in [("yyyy-MM-dd HH:mm:ssZZZZZ", nil), ("yyyy-MM-dd HH:mm:ssZ", nil), ("yyyy-MM-dd HH:mm:ss", "UTC"), ("yyyy-MM-dd", "UTC")] as [(String, String?)] {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = fmt
            if let tz { f.timeZone = TimeZone(identifier: tz) }
            if let d = f.date(from: t) { return d }
        }
        // "2026-01-01 00:00:00+00" (an offset of hours only): complete it
        if let plus = t.lastIndex(where: { $0 == "+" || $0 == "-" }), t.distance(from: plus, to: t.endIndex) == 3, t.contains(":") { return parseDate(t + ":00") }
        return nil
    }

    /// A partition with no upper end (`TO (MAXVALUE)`): the table can never run out of partitions, whatever the date.
    static func isOpenEnded(_ bound: String) -> Bool {
        guard let r = bound.range(of: " TO (") else { return false }
        return bound[r.upperBound...].uppercased().contains("MAXVALUE")
    }

    /// What needs attention, worst first. `leadDays`: how far ahead the last partition should reach.
    static func findings(_ tables: [PGPartitionedTable], now: Date = Date(), leadDays: Int = 7) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for t in tables {
            if t.defaultHasRows == true {
                out.append(HealthIssue(severity: .warning, text: "\(t.id) has rows in its DEFAULT partition: they belong to a partition that does not exist yet. Create it, then move the rows (they block creating a partition for their range)."))
            }
            guard t.strategy == "RANGE", !t.partitions.contains(where: { !$0.isDefault && isOpenEnded($0.bound) }) else { continue }
            let uppers = t.partitions.filter { !$0.isDefault }.compactMap { upperDate($0.bound) }
            guard let last = uppers.max() else { continue }
            let days = last.timeIntervalSince(now) / 86_400
            if days < 0 {
                out.append(HealthIssue(severity: t.partitions.contains { $0.isDefault } ? .warning : .critical,
                                       text: "\(t.id): the last partition ended \(OracleHealth.duration(-last.timeIntervalSince(now))) ago." + (t.partitions.contains { $0.isDefault } ? " New rows go to the DEFAULT partition." : " Inserts of current data fail.")))
            } else if days < Double(leadDays) {
                out.append(HealthIssue(severity: .warning, text: "\(t.id): the last partition ends in \(OracleHealth.duration(last.timeIntervalSince(now))). Create the next ones before it runs out."))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    /// One cheap query for the status dot and the alerts (F61): the range-partitioned tables and the bounds of their partitions. No sizes, no row counts and no look into
    /// the DEFAULT partitions (the Partitions screen does those): it must cost almost nothing, because it runs on every status check.
    static let partitionStatusSQL = """
    SELECT n.nspname::text AS s, c.relname::text AS t, pg_get_partkeydef(c.oid) AS k,
           (SELECT string_agg(pg_get_expr(ch.relpartbound, ch.oid), E'\\n') FROM pg_inherits i JOIN pg_class ch ON ch.oid = i.inhrelid WHERE i.inhparent = c.oid) AS bounds
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind = 'p' AND NOT c.relispartition AND pg_get_partkeydef(c.oid) LIKE 'RANGE%' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY 1, 2 LIMIT 2000
    """

    /// Never throws: a check that cannot run adds nothing to the dot.
    static func partitionStatus(on conn: PostgresConnection) async -> [PGPartitionedTable] {
        ((try? await rows(conn, partitionStatusSQL)) ?? []).compactMap { r in
            guard let s = try? r["s"].decode(String.self), let t = try? r["t"].decode(String.self) else { return nil }
            let bounds = (((try? r["bounds"].decode(String?.self)) ?? nil) ?? "").split(separator: "\n").map(String.init)
            return PGPartitionedTable(schema: s, name: t, key: ((try? r["k"].decode(String?.self)) ?? nil) ?? "RANGE", partitions: bounds.enumerated().map { PGPartition(name: "p\($0.offset)", bound: $0.element, estimatedRows: nil, approxBytes: 0) },
                                      defaultHasRows: nil)
        }
    }

    static func partitionedTables(_ db: DirectDatabase, password: String) async throws -> [PGPartitionedTable] {
        try await withConnection(db, password: password) { conn in
            _ = try? await rows(conn, "SET lock_timeout = '2s'")
            let tops = try await rows(conn, """
            SELECT c.oid::int8 AS oid, n.nspname::text AS s, c.relname::text AS t, pg_get_partkeydef(c.oid) AS k
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE c.relkind = 'p' AND NOT c.relispartition AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
             ORDER BY 2, 3 LIMIT 200
            """)
            var out: [PGPartitionedTable] = []
            for t in tops {
                guard let oid = try? t["oid"].decode(Int64.self), let s = try? t["s"].decode(String.self), let n = try? t["t"].decode(String.self) else { continue }
                let parts: [(PGPartition, String)] = ((try? await rows(conn, """
                SELECT ns.nspname::text AS s, ch.relname::text AS name, pg_get_expr(ch.relpartbound, ch.oid) AS bound, ch.reltuples::int8 AS tuples,
                       (ch.relpages::int8 * current_setting('block_size')::int8) AS bytes
                  FROM pg_inherits i JOIN pg_class ch ON ch.oid = i.inhrelid JOIN pg_namespace ns ON ns.oid = ch.relnamespace
                 WHERE i.inhparent = \(oid)::oid ORDER BY ch.relname
                """)) ?? []).compactMap { r in
                    guard let name = try? r["name"].decode(String.self), let ns = try? r["s"].decode(String.self) else { return nil }
                    let tuples = (try? r["tuples"].decode(Int64?.self)) ?? nil
                    return (PGPartition(name: name, bound: ((try? r["bound"].decode(String?.self)) ?? nil) ?? "?", estimatedRows: (tuples ?? -1) >= 0 ? tuples : nil,
                                        approxBytes: (try? r["bytes"].decode(Int64.self)) ?? 0), ns)
                }
                var defaultHasRows: Bool?
                if let d = parts.first(where: { $0.0.isDefault }) {
                    let q = "SELECT EXISTS (SELECT 1 FROM ONLY \(RoleAdmin.quoteIdent(d.1)).\(RoleAdmin.quoteIdent(d.0.name))) AS x"
                    defaultHasRows = (try? await rows(conn, q).first?["x"].decode(Bool.self))
                }
                out.append(PGPartitionedTable(schema: s, name: n, key: ((try? t["k"].decode(String?.self)) ?? nil) ?? "?", partitions: parts.map(\.0), defaultHasRows: defaultHasRows))
            }
            return out
        }
    }
}
