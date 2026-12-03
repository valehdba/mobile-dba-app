import Foundation
import PostgresNIO

// F50: how much of each table is empty space (bloat), estimated from the statistics, the way the well-known bloat queries do: the table should need about
// rows / rows-per-page pages (from the average column widths in pg_stats); pages beyond that are wasted. It is an ESTIMATE of the table's own pages (not its
// indexes or TOAST): it needs the table to have been analyzed, it is wrong for a table with very uneven row sizes, and tables with columns that cannot be
// estimated (type `name`, columns without statistics) are marked as unreliable. Read-only: the catalogs only, no pgstattuple, nothing is scanned.

struct BloatRow: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let heapBytes: Int64
    let wastedBytes: Int64
    let unreliable: Bool
    var id: String { "\(schema).\(table)" }
    var fraction: Double { heapBytes > 0 ? min(1, max(0, Double(wastedBytes) / Double(heapBytes))) : 0 }
}

enum BloatRules {
    /// A table worth mentioning: a real share of waste and enough bytes to matter.
    static func notable(_ rows: [BloatRow], minBytes: Int64 = 8 << 20, minFraction: Double = 0.20) -> [BloatRow] {
        rows.filter { !$0.unreliable && $0.wastedBytes >= minBytes && $0.fraction >= minFraction }.sorted { $0.wastedBytes > $1.wastedBytes }
    }

    static func findings(_ rows: [BloatRow]) -> [HealthIssue] {
        let n = notable(rows)
        guard let worst = n.first else { return [] }
        let total = n.reduce(Int64(0)) { $0 + $1.wastedBytes }
        let pct = Int((worst.fraction * 100).rounded())
        let sev: Severity = (worst.fraction >= 0.5 && worst.wastedBytes >= 1 << 30) ? .critical : .warning
        return [HealthIssue(severity: sev, text: "\(worst.id) is about \(pct) % empty space (\(formatBytes(worst.wastedBytes)))" + (n.count > 1 ? ", and \(n.count - 1) more tables are bloated (\(formatBytes(total)) in all)." : "."))]
    }

    /// The same table, in plain words.
    static func advice(_ r: BloatRow) -> String {
        "Plain VACUUM only makes the space reusable; it does not shrink the file. To give it back: VACUUM FULL (locks the table) or pg_repack (online), after finding out why it bloated (long transactions, a delete or update that touched most rows)."
    }
}

extension PostgresDirect {
    /// The estimate. `ma` is the data alignment (8 on 64-bit builds); 24 is the page header, 23 the tuple header before the null bitmap.
    static let bloatSQL = """
    SELECT schemaname, tblname, (heappages * bs)::int8 AS heap_bytes,
           (GREATEST(0, heappages - est_pages) * bs)::int8 AS wasted_bytes, is_na
      FROM (
        SELECT schemaname, tblname, heappages, bs, is_na,
               ceil(reltuples / (((bs - page_hdr) * fillfactor) / (tpl_size * 100))) AS est_pages
          FROM (
            SELECT schemaname, tblname, reltuples, heappages, bs, page_hdr, fillfactor, is_na,
                   (4 + tpl_hdr + tpl_data + 2 * ma
                      - CASE WHEN tpl_hdr::int % ma = 0 THEN ma ELSE tpl_hdr::int % ma END
                      - CASE WHEN ceil(tpl_data)::int % ma = 0 THEN ma ELSE ceil(tpl_data)::int % ma END) AS tpl_size
              FROM (
                SELECT ns.nspname AS schemaname, tbl.relname AS tblname, tbl.reltuples, tbl.relpages AS heappages,
                       coalesce(substring(array_to_string(tbl.reloptions, ' ') FROM 'fillfactor=([0-9]+)')::smallint, 100) AS fillfactor,
                       current_setting('block_size')::numeric AS bs,
                       CASE WHEN version() ~ 'mingw32' OR version() ~ '64-bit|x86_64|ppc64|ia64|amd64|aarch64|arm64' THEN 8 ELSE 4 END AS ma,
                       24 AS page_hdr,
                       23 + CASE WHEN max(coalesce(s.null_frac, 0)) > 0 THEN (7 + count(s.attname)) / 8 ELSE 0 END AS tpl_hdr,
                       sum((1 - coalesce(s.null_frac, 0)) * coalesce(s.avg_width, 0)) AS tpl_data,
                       bool_or(att.atttypid = 'pg_catalog.name'::regtype) OR sum(CASE WHEN att.attnum > 0 THEN 1 ELSE 0 END) <> count(s.attname) AS is_na
                  FROM pg_attribute att
                  JOIN pg_class tbl ON att.attrelid = tbl.oid
                  JOIN pg_namespace ns ON ns.oid = tbl.relnamespace
                  LEFT JOIN pg_stats s ON s.schemaname = ns.nspname AND s.tablename = tbl.relname AND s.inherited = false AND s.attname = att.attname
                 WHERE NOT att.attisdropped AND att.attnum > 0 AND tbl.relkind IN ('r', 'm')
                   AND ns.nspname NOT IN ('pg_catalog', 'information_schema') AND ns.nspname !~ '^pg_toast'
                   AND tbl.relpages >= 128 AND tbl.reltuples > 0
                 GROUP BY ns.nspname, tbl.relname, tbl.reltuples, tbl.relpages, tbl.reloptions
              ) a
          ) b
      ) c
     ORDER BY (GREATEST(0, heappages - est_pages) * bs) DESC NULLS LAST LIMIT 25
    """

    static func bloatEstimate(_ db: DirectDatabase, password: String) async throws -> [BloatRow] {
        try await withConnection(db, password: password) { conn in
            _ = try? await rows(conn, "SET lock_timeout = '2s'")
            return try await rows(conn, bloatSQL).compactMap { r in
                guard let s = try? r["schemaname"].decode(String.self), let t = try? r["tblname"].decode(String.self), let h = try? r["heap_bytes"].decode(Int64.self) else { return nil }
                return BloatRow(schema: s, table: t, heapBytes: h, wastedBytes: (try? r["wasted_bytes"].decode(Int64?.self)) ?? 0 ?? 0, unreliable: (try? r["is_na"].decode(Bool?.self)) ?? true ?? true)
            }
        }
    }
}
