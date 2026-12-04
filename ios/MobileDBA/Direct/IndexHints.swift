import Foundation
import PostgresNIO

// F40: indexes that cost something and give nothing, and tables that may be missing one. PostgreSQL only. Read-only: nothing is created or dropped here.
//
//  * DUPLICATE: two indexes of the same kind on the same table with the same columns, operator classes, collations, order and predicate: one is enough.
//  * COVERED: a plain btree index on (a) when another on (a, b) exists: the longer one serves every lookup the shorter one does (unless the shorter one is
//    unique or backs a constraint, which it must stay for).
//  * UNUSED: never scanned since the statistics were reset, not unique, not behind a constraint, and big enough to matter. Said with HOW LONG the statistics
//    cover, because "never used in 2 hours" is not "never used".
//  * READ BY SEQUENTIAL SCANS: a big table that is scanned in full far more often than an index is used on it.
//  * NO PRIMARY KEY (F73): a table that cannot name one row, and that logical replication refuses to update or delete from.
//  * FOREIGN KEY WITHOUT AN INDEX (F56): deleting or changing a row of the referenced table makes PostgreSQL look for referencing rows in the other table; without
//    an index on the foreign key columns that is a scan of the whole table for each such row, and it holds locks while it does.
// Every finding is a question for a person ("is this index needed?"), not an order: the sentences say what to check. Sizes come from the catalog's page
// counts (the size functions take a lock on every table, see F36), so they are as fresh as the last vacuum or analyze.

struct PGIndexInfo: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let name: String
    let definition: String
    let accessMethod: String         // btree, hash, gin ...
    let columns: [Int]               // pg_index.indkey (0 = an expression)
    let opclasses: [String]
    let collations: [String]
    let options: [String]
    let predicate: String            // the WHERE of a partial index, or ""
    let expressions: String          // the expressions of an expression index, or ""
    let unique: Bool
    let primary: Bool
    let valid: Bool
    let backsConstraint: Bool
    let sizeBytes: Int64
    let scans: Int64
    var id: String { "\(schema).\(name)" }
    var tableId: String { "\(schema).\(table)" }
    var isPlainBtree: Bool { accessMethod == "btree" && predicate.isEmpty && expressions.isEmpty && !columns.contains(0) }
    /// Same table, same kind, same everything but the name.
    var signature: String { [tableId, accessMethod, columns.map(String.init).joined(separator: ","), opclasses.joined(separator: ","), collations.joined(separator: ","),
                             options.joined(separator: ","), predicate, expressions].joined(separator: "|") }
    /// Cannot be dropped without changing what the database guarantees.
    var mustStay: Bool { primary || unique || backsConstraint }
}

struct PGTableScans: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let rows: Int64
    let seqScans: Int64
    let indexScans: Int64
    let seqRowsRead: Int64
    var id: String { "\(schema).\(table)" }
}

struct IndexFinding: Identifiable, Equatable {
    enum Kind: String, Equatable { case duplicate, covered, unused, sequentialScans, foreignKey, noPrimaryKey }
    let kind: Kind
    let severity: Severity
    let title: String
    let detail: String
    let indexes: [PGIndexInfo]
    let table: String?
    var statement: String? = nil          // SQL to copy (never run)
    var id: String { kind.rawValue + "|" + (indexes.map(\.id).joined(separator: ",")) + "|" + (table ?? "") }
}

struct PGForeignKey: Identifiable, Equatable, Sendable {
    let name: String
    let schema: String
    let table: String                // the referencing table
    let columns: [Int]               // attribute numbers, in the key's order
    let columnNames: [String]
    let referenced: String           // schema.table
    let rows: Int64                  // the planner's estimate for the referencing table
    var id: String { "\(schema).\(table).\(name)" }
    var tableId: String { "\(schema).\(table)" }
}

/// F73: an ordinary table with no primary key and no replica identity that logical replication could use.
struct PGKeylessTable: Identifiable, Equatable, Sendable {
    let schema: String
    let table: String
    let rows: Int64
    let hasUniqueIndex: Bool         // a valid, whole-table unique index exists (a candidate for the key)
    let published: Bool              // part of a publication: UPDATE and DELETE on it are refused
    var id: String { "\(schema).\(table)" }
}

struct IndexReport: Equatable, Sendable {
    let indexes: [PGIndexInfo]
    let tables: [PGTableScans]
    let statsSince: Date?
    let now: Date
    var foreignKeys: [PGForeignKey] = []
    var keyless: [PGKeylessTable] = []
}

enum IndexHints {
    static let minUnusedBytes: Int64 = 8 << 20
    static let minStatsDays = 7.0
    static let minSeqScans: Int64 = 100
    static let minSeqRows: Int64 = 50_000

    /// Groups of indexes that are the same index under different names. The one to keep is the one that must stay (unique, a primary key, behind a constraint)
    /// or, failing that, the first by name; the others are the findings.
    static func duplicates(_ idx: [PGIndexInfo]) -> [IndexFinding] {
        var out: [IndexFinding] = []
        let groups = Dictionary(grouping: idx.filter(\.valid)) { $0.signature + "|" + ($0.unique ? "u" : "n") }
        for (_, g) in groups where g.count > 1 {
            func rank(_ i: PGIndexInfo) -> Int { i.primary ? 0 : (i.backsConstraint ? 1 : (i.unique ? 2 : 3)) }       // keep the primary key, then a constraint's, then a unique one
            let sorted = g.sorted { (rank($0), $0.name) < (rank($1), $1.name) }
            let keep = sorted[0], extra = Array(sorted.dropFirst())
            let freed = extra.map(\.sizeBytes).reduce(0, +)
            out.append(IndexFinding(kind: .duplicate, severity: .warning, title: "\(extra.map(\.name).joined(separator: ", ")) duplicate\(extra.count == 1 ? "s" : "") \(keep.name)",
                                    detail: "Same columns, same kind, same everything on \(keep.tableId): every write pays for each of them and one is enough. Check that nothing refers to \(extra.count == 1 ? "it" : "them") by name (an index hint, a constraint) before dropping" + (freed > 0 ? " (about \(formatBytes(freed)) back)." : "."),
                                    indexes: sorted, table: keep.tableId))
        }
        return out.sorted { $0.title < $1.title }
    }

    /// A shorter plain btree index whose columns are the start of a longer one's.
    static func covered(_ idx: [PGIndexInfo]) -> [IndexFinding] {
        let plain = idx.filter { $0.valid && $0.isPlainBtree }
        var out: [IndexFinding] = []
        for a in plain where !a.mustStay {
            let hit = plain.first { b in
                b.id != a.id && b.tableId == a.tableId && b.columns.count > a.columns.count && Array(b.columns.prefix(a.columns.count)) == a.columns
                    && Array(b.opclasses.prefix(a.opclasses.count)) == a.opclasses && Array(b.collations.prefix(a.collations.count)) == a.collations
                    && Array(b.options.prefix(a.options.count)) == a.options
            }
            if let b = hit {
                out.append(IndexFinding(kind: .covered, severity: .warning, title: "\(a.name) is covered by \(b.name)",
                                        detail: "\(a.name) indexes the start of what \(b.name) indexes on \(a.tableId), so \(b.name) serves the same lookups. Dropping \(a.name) would save about \(formatBytes(a.sizeBytes)) and the cost of maintaining it. (Keep it if a query wants a smaller index for a fast scan, or it is the only one used for ordering by those columns alone.)",
                                        indexes: [a, b], table: a.tableId))
            }
        }
        // a non-unique index with the same columns as a unique one is the same case
        for a in idx where a.valid && !a.mustStay && a.isPlainBtree {
            if let u = idx.first(where: { $0.valid && $0.unique && $0.isPlainBtree && $0.id != a.id && $0.tableId == a.tableId && $0.columns == a.columns && $0.opclasses == a.opclasses }),
               !out.contains(where: { $0.indexes.first?.id == a.id }) {
                out.append(IndexFinding(kind: .covered, severity: .warning, title: "\(a.name) is covered by the unique \(u.name)",
                                        detail: "\(u.name) is unique on the same columns of \(a.tableId) and serves every lookup \(a.name) does.", indexes: [a, u], table: a.tableId))
            }
        }
        return out.sorted { $0.title < $1.title }
    }

    /// Big, never scanned. `daysOfStatistics` is how long the counters have been collecting: under a week it is only a hint.
    static func unused(_ idx: [PGIndexInfo], daysOfStatistics: Double?, minBytes: Int64 = IndexHints.minUnusedBytes) -> [IndexFinding] {
        let days = daysOfStatistics
        return idx.filter { $0.valid && $0.scans == 0 && !$0.mustStay && $0.sizeBytes >= minBytes }.sorted { $0.sizeBytes > $1.sizeBytes }.map { i in
            let cover = days.map { $0 >= minStatsDays ? "The statistics cover \(Int($0)) days." : "The statistics cover only \(String(format: "%.1f", $0)) days: it may simply not have been needed yet." } ?? "How long the statistics cover is not known."
            return IndexFinding(kind: .unused, severity: (days ?? 0) >= minStatsDays ? .warning : .ok,
                                title: "\(i.name) has never been used (\(formatBytes(i.sizeBytes)))",
                                detail: "No scan of \(i.name) on \(i.tableId) since the statistics were reset. \(cover) A monthly report, a failover replica or a rare job may still need it: check before dropping. (Scans on a standby are counted on the standby.)",
                                indexes: [i], table: i.tableId)
        }
    }

    /// Big tables read in full far more often than through an index.
    static func sequentialScans(_ tables: [PGTableScans]) -> [IndexFinding] {
        tables.filter { $0.rows >= minSeqRows && $0.seqScans >= minSeqScans && $0.seqScans > 5 * $0.indexScans }
            .sorted { $0.seqRowsRead > $1.seqRowsRead }.prefix(10).map { t in
                let avg = t.seqScans > 0 ? t.seqRowsRead / t.seqScans : 0
                return IndexFinding(kind: .sequentialScans, severity: .warning, title: "\(t.id) is read in full \(t.seqScans.formatted()) times",
                                    detail: "About \(t.rows.formatted()) rows, \(t.seqScans.formatted()) sequential scans (\(avg.formatted()) rows each) against \(t.indexScans.formatted()) index scans. A query that filters on a column nobody indexed would look like this. Find it in Top SQL (by rows or reads) and look at its plan.",
                                    indexes: [], table: t.id)
            }
    }

    static let minForeignKeyRows: Int64 = 10_000

    /// An index serves a foreign key when it is valid, covers the whole table (not partial), is not an expression index, and its LEADING columns are exactly the key's
    /// columns (in any order). Anything else leaves a scan of the table for every change in the referenced one. Small tables are not worth a line.
    static func foreignKeysWithoutIndex(_ fks: [PGForeignKey], indexes: [PGIndexInfo], minRows: Int64 = minForeignKeyRows) -> [IndexFinding] {
        let byTable = Dictionary(grouping: indexes.filter { $0.valid && $0.predicate.isEmpty && $0.expressions.isEmpty && !$0.columns.contains(0) && ["btree", "hash"].contains($0.accessMethod) }, by: \.tableId)
        return fks.filter { $0.rows >= minRows && !$0.columns.isEmpty }.compactMap { fk in
            let k = fk.columns.count
            let served = (byTable[fk.tableId] ?? []).contains { i in i.columns.count >= k && Set(i.columns.prefix(k)) == Set(fk.columns) && (i.accessMethod == "btree" || k == 1) }
            if served { return nil }
            let cols = fk.columnNames.joined(separator: ", ")
            return IndexFinding(kind: .foreignKey, severity: .warning, title: "\(fk.tableId) (\(cols)) has no index for its foreign key to \(fk.referenced)",
                                detail: "About \(fk.rows.formatted()) rows. Every delete or key change in \(fk.referenced) has to find the matching rows here: without an index that is a scan of the whole table for each one, holding locks meanwhile. Joins on these columns are slow for the same reason. Check that the columns are not already served by an index in another order, then build one without blocking writes (the statement is below, to copy).",
                                indexes: [], table: fk.tableId, statement: "CREATE INDEX CONCURRENTLY ON \(fk.tableId) (\(cols));")
        }.sorted { ($0.table ?? "") < ($1.table ?? "") }.prefix(30).map { $0 }
    }

    static let minKeylessRows: Int64 = 1_000

    /// A table with no primary key has no way to name one row: duplicates get in, a row cannot be addressed for a safe fix-up, and when the table is published for
    /// logical replication every UPDATE and DELETE on it fails. Small tables are not worth a line.
    static func tablesWithoutPrimaryKey(_ tables: [PGKeylessTable], minRows: Int64 = minKeylessRows) -> [IndexFinding] {
        tables.filter { $0.rows >= minRows }.map { t in
            let how = t.hasUniqueIndex ? "It already has a unique index: if its columns are never NULL, make it the primary key (ALTER TABLE ... ADD PRIMARY KEY USING INDEX ...)." : "Pick the columns that identify a row and add a primary key (ALTER TABLE ... ADD PRIMARY KEY (...)), after removing duplicates."
            let pub = t.published ? " It is part of a publication, so UPDATE and DELETE on it are refused until it has a primary key or a replica identity (ALTER TABLE ... REPLICA IDENTITY USING INDEX ... or FULL)." : ""
            return IndexFinding(kind: .noPrimaryKey, severity: .warning, title: "\(t.id) has no primary key",
                                detail: "About \(t.rows.formatted()) rows and no primary key: nothing stops duplicate rows, and a single row cannot be addressed safely." + pub + " " + how,
                                indexes: [], table: t.id)
        }.sorted { ($0.table ?? "") < ($1.table ?? "") }.prefix(30).map { $0 }
    }

    static func all(_ r: IndexReport, minUnusedBytes: Int64 = IndexHints.minUnusedBytes) -> [IndexFinding] {
        let days = r.statsSince.map { r.now.timeIntervalSince($0) / 86_400 }
        return duplicates(r.indexes) + covered(r.indexes) + unused(r.indexes, daysOfStatistics: days, minBytes: minUnusedBytes) + sequentialScans(r.tables)
            + foreignKeysWithoutIndex(r.foreignKeys, indexes: r.indexes) + tablesWithoutPrimaryKey(r.keyless)
    }
}

extension PostgresDirect {
    static let indexesSQL = """
    SELECT n.nspname::text AS schema, t.relname::text AS tbl, c.relname::text AS idx, pg_get_indexdef(i.indexrelid)::text AS def, am.amname::text AS am,
           i.indkey::text AS cols, i.indclass::text AS classes, i.indcollation::text AS colls, i.indoption::text AS opts,
           coalesce(pg_get_expr(i.indpred, i.indrelid), '') AS pred, coalesce(pg_get_expr(i.indexprs, i.indrelid), '') AS exprs,
           i.indisunique AS uniq, i.indisprimary AS pk, i.indisvalid AS valid,
           EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid) AS backs,
           (c.relpages::int8 * current_setting('block_size')::int8) AS size, coalesce(s.idx_scan, 0)::int8 AS scans
      FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace
      JOIN pg_am am ON am.oid = c.relam LEFT JOIN pg_stat_user_indexes s ON s.indexrelid = i.indexrelid
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast' AND t.relkind IN ('r', 'm')
     ORDER BY n.nspname, t.relname, c.relname LIMIT 3000
    """

    static let tableScansSQL = """
    SELECT schemaname::text AS schema, relname::text AS tbl, n_live_tup::int8 AS rows, coalesce(seq_scan, 0)::int8 AS seq, coalesce(idx_scan, 0)::int8 AS idx,
           coalesce(seq_tup_read, 0)::int8 AS seq_rows
      FROM pg_stat_user_tables WHERE n_live_tup >= 50000 AND coalesce(seq_scan, 0) >= 100
     ORDER BY seq_tup_read DESC NULLS LAST LIMIT 200
    """

    static let foreignKeysSQL = """
    SELECT con.conname::text AS name, n.nspname::text AS schema, c.relname::text AS tbl, array_to_string(con.conkey, ' ') AS cols,
           (SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY k.ord) FROM unnest(con.conkey) WITH ORDINALITY k(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum) AS colnames,
           (fn.nspname || '.' || fc.relname) AS refd, GREATEST(c.reltuples, 0)::int8 AS rows
      FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_class fc ON fc.oid = con.confrelid JOIN pg_namespace fn ON fn.oid = fc.relnamespace
     WHERE con.contype = 'f' AND c.relkind = 'r' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY c.reltuples DESC LIMIT 500
    """

    /// Ordinary tables (not partitions: the key is on the parent) without a primary key and without a replica identity of their own.
    static let keylessSQL = """
    SELECT n.nspname::text AS schema, c.relname::text AS tbl, GREATEST(c.reltuples, 0)::int8 AS rows,
           EXISTS (SELECT 1 FROM pg_index u WHERE u.indrelid = c.oid AND u.indisunique AND u.indisvalid AND u.indpred IS NULL) AS uniq,
           EXISTS (SELECT 1 FROM pg_publication_tables p WHERE p.schemaname = n.nspname AND p.tablename = c.relname) AS published
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind = 'r' AND NOT c.relispartition AND c.relreplident NOT IN ('i', 'f')
       AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
       AND NOT EXISTS (SELECT 1 FROM pg_index k WHERE k.indrelid = c.oid AND k.indisprimary)
       AND c.reltuples >= 1000
     ORDER BY c.reltuples DESC LIMIT 200
    """

    static func indexReport(_ db: DirectDatabase, password: String) async throws -> IndexReport {
        try await withConnection(db, password: password) { conn in
            func words(_ s: String?) -> [String] { (s ?? "").split(separator: " ").map(String.init) }
            let indexes: [PGIndexInfo] = try await rows(conn, indexesSQL).compactMap { r in
                guard let schema = try? r["schema"].decode(String.self), let tbl = try? r["tbl"].decode(String.self), let idx = try? r["idx"].decode(String.self) else { return nil }
                return PGIndexInfo(schema: schema, table: tbl, name: idx, definition: (try? r["def"].decode(String.self)) ?? "", accessMethod: (try? r["am"].decode(String.self)) ?? "btree",
                                   columns: words(try? r["cols"].decode(String.self)).compactMap(Int.init), opclasses: words(try? r["classes"].decode(String.self)),
                                   collations: words(try? r["colls"].decode(String.self)), options: words(try? r["opts"].decode(String.self)),
                                   predicate: (try? r["pred"].decode(String.self)) ?? "", expressions: (try? r["exprs"].decode(String.self)) ?? "",
                                   unique: (try? r["uniq"].decode(Bool.self)) ?? false, primary: (try? r["pk"].decode(Bool.self)) ?? false, valid: (try? r["valid"].decode(Bool.self)) ?? true,
                                   backsConstraint: (try? r["backs"].decode(Bool.self)) ?? false, sizeBytes: (try? r["size"].decode(Int64.self)) ?? 0, scans: (try? r["scans"].decode(Int64.self)) ?? 0)
            }
            let tables: [PGTableScans] = ((try? await rows(conn, tableScansSQL)) ?? []).compactMap { r in
                guard let s = try? r["schema"].decode(String.self), let t = try? r["tbl"].decode(String.self) else { return nil }
                return PGTableScans(schema: s, table: t, rows: (try? r["rows"].decode(Int64.self)) ?? 0, seqScans: (try? r["seq"].decode(Int64.self)) ?? 0,
                                    indexScans: (try? r["idx"].decode(Int64.self)) ?? 0, seqRowsRead: (try? r["seq_rows"].decode(Int64.self)) ?? 0)
            }
            let since = (try? await rows(conn, "SELECT stats_reset AS r FROM pg_stat_database WHERE datname = current_database()").first?["r"].decode(Date?.self)) ?? nil
            let fks: [PGForeignKey] = ((try? await rows(conn, foreignKeysSQL)) ?? []).compactMap { r in
                guard let n = try? r["name"].decode(String.self), let s = try? r["schema"].decode(String.self), let t = try? r["tbl"].decode(String.self),
                      let refd = try? r["refd"].decode(String.self) else { return nil }
                return PGForeignKey(name: n, schema: s, table: t, columns: words(try? r["cols"].decode(String.self)).compactMap(Int.init),
                                    columnNames: ((try? r["colnames"].decode(String.self)) ?? "").components(separatedBy: ", ").filter { !$0.isEmpty },
                                    referenced: refd, rows: (try? r["rows"].decode(Int64.self)) ?? 0)
            }
            let keyless: [PGKeylessTable] = ((try? await rows(conn, keylessSQL)) ?? []).compactMap { r in
                guard let s = try? r["schema"].decode(String.self), let t = try? r["tbl"].decode(String.self) else { return nil }
                return PGKeylessTable(schema: s, table: t, rows: (try? r["rows"].decode(Int64.self)) ?? 0, hasUniqueIndex: (try? r["uniq"].decode(Bool.self)) ?? false,
                                      published: (try? r["published"].decode(Bool.self)) ?? false)
            }
            return IndexReport(indexes: indexes, tables: tables, statsSince: since, now: Date(), foreignKeys: fks, keyless: keyless)
        }
    }
}
