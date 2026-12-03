import Foundation
import PostgresNIO

// F45: one table of a PostgreSQL database on one page: columns, indexes, constraints, where the size goes, how it is used (scans, writes, dead rows,
// vacuum and analyze) and what to look at. Read-only catalog queries, each on its own so a missing grant drops that part and nothing else.

struct PGColumn: Equatable, Identifiable, Sendable {
    let position: Int
    let name: String
    let type: String
    let notNull: Bool
    let defaultExpr: String?
    var id: Int { position }
}

struct PGTableIndex: Equatable, Identifiable, Sendable {
    let name: String
    let definition: String
    let bytes: Int64
    let scans: Int64?
    let primary: Bool
    let unique: Bool
    let valid: Bool
    var id: String { name }
}

struct PGConstraint: Equatable, Identifiable, Sendable {
    let name: String
    let kind: String            // primary key, unique, foreign key, check, exclusion, trigger
    let definition: String
    var id: String { name }

    static func kindName(_ code: String) -> String {
        switch code {
        case "p": return "primary key"
        case "u": return "unique"
        case "f": return "foreign key"
        case "c": return "check"
        case "x": return "exclusion"
        case "t": return "constraint trigger"
        default: return code
        }
    }
}

struct PGTableUse: Equatable, Sendable {
    var live: Int64?, dead: Int64?
    var seqScans: Int64?, idxScans: Int64?
    var inserts: Int64?, updates: Int64?, deletes: Int64?, hotUpdates: Int64?
    var lastVacuum: Date?, lastAutovacuum: Date?, lastAnalyze: Date?, lastAutoanalyze: Date?
    var modsSinceAnalyze: Int64?

    var deadFraction: Double? {
        guard let live, let dead, live + dead > 0 else { return nil }
        return Double(dead) / Double(live + dead)
    }
    var lastVacuumAny: Date? { [lastVacuum, lastAutovacuum].compactMap { $0 }.max() }
    var lastAnalyzeAny: Date? { [lastAnalyze, lastAutoanalyze].compactMap { $0 }.max() }
    /// Share of updates that were HOT (stayed on the page, no index entry written), 0...1.
    var hotShare: Double? {
        guard let updates, let hotUpdates, updates > 0 else { return nil }
        return min(1, Double(hotUpdates) / Double(updates))
    }
    /// Share of reads that were sequential scans, 0...1.
    var seqShare: Double? {
        guard let seqScans, let idxScans, seqScans + idxScans > 0 else { return nil }
        return Double(seqScans) / Double(seqScans + idxScans)
    }
}

struct PGTableDetail: Equatable, Sendable {
    let schema: String
    let name: String
    let kind: String                    // table, partitioned table, materialized view
    let owner: String?
    let estimatedRows: Int64?           // pg_class.reltuples; nil when the table was never analyzed (-1)
    let heapBytes: Int64?
    let indexBytes: Int64?
    let toastBytes: Int64?
    let totalBytes: Int64?
    let xidAge: Int64?                  // age(relfrozenxid)
    let options: [String]               // reloptions such as fillfactor=70
    let partitionOf: String?
    let columns: [PGColumn]?
    let indexes: [PGTableIndex]?
    let constraints: [PGConstraint]?
    let use: PGTableUse?
}

enum TableDetailRules {
    /// What deserves a look on this table, worst first. Pure, so each rule is unit-tested.
    static func findings(_ t: PGTableDetail, now: Date = Date()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        let hasPrimary = t.constraints?.contains { $0.kind == "primary key" }
        if t.kind == "table", hasPrimary == false {
            out.append(HealthIssue(severity: .warning, text: "No primary key: logical replication cannot replicate updates and deletes of this table, and duplicates are not prevented."))
        }
        if let bad = t.indexes?.filter({ !$0.valid }), !bad.isEmpty {
            out.append(HealthIssue(severity: .warning, text: "Invalid index \(bad[0].name): the planner ignores it and writes still pay for it."))
        }
        if let u = t.use, let dead = u.dead, let frac = u.deadFraction, dead >= 1_000, frac >= 0.10 {
            let last = u.lastVacuumAny.map { "last vacuum \(OracleHealth.duration(now.timeIntervalSince($0))) ago" } ?? "never vacuumed"
            out.append(HealthIssue(severity: frac >= 0.30 ? .critical : .warning, text: "\(Int((frac * 100).rounded())) % of the rows are dead (\(compactCount(dead))); \(last)."))
        }
        if let u = t.use, let seq = u.seqScans, let idx = u.idxScans, let rows = t.estimatedRows, rows >= 10_000, seq >= 100, seq > idx * 4 {
            out.append(HealthIssue(severity: .warning, text: "Read mostly by sequential scans (\(compactCount(seq)) against \(compactCount(idx)) index scans) although it has about \(compactCount(rows)) rows: an index may be missing."))
        }
        if let u = t.use, let mods = u.modsSinceAnalyze, let rows = t.estimatedRows, rows > 0, mods > max(10_000, rows), (u.lastAnalyzeAny.map { now.timeIntervalSince($0) > 86_400 } ?? true) {
            out.append(HealthIssue(severity: .warning, text: "\(compactCount(mods)) rows changed since the last analyze: the planner's estimates for this table are out of date."))
        }
        if let age = t.xidAge, age >= 1_000_000_000 {
            out.append(HealthIssue(severity: age >= 1_500_000_000 ? .critical : .warning, text: "Transaction ID age \(compactCount(age)): this table needs a freezing vacuum before the wraparound limit."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// Everything the page shows, as text for the share sheet.
    static func text(_ t: PGTableDetail, now: Date = Date()) -> String {
        var s = "\(t.schema).\(t.name) (\(t.kind))"
        if let o = t.owner { s += ", owner \(o)" }
        s += "\n"
        if let total = t.totalBytes {
            s += "Size \(formatBytes(total))"
            if let h = t.heapBytes, let i = t.indexBytes { s += " (table \(formatBytes(h)), indexes \(formatBytes(i))" + (t.toastBytes.map { ", TOAST \(formatBytes($0))" } ?? "") + ")" }
            s += "\n"
        }
        if let r = t.estimatedRows { s += "About \(compactCount(r)) rows\n" }
        if let cols = t.columns {
            s += "\nColumns\n"
            for c in cols { s += "  \(c.name) \(c.type)" + (c.notNull ? " NOT NULL" : "") + (c.defaultExpr.map { " DEFAULT \($0)" } ?? "") + "\n" }
        }
        if let idx = t.indexes, !idx.isEmpty {
            s += "\nIndexes\n"
            for i in idx { s += "  \(i.definition) -- \(formatBytes(i.bytes))" + (i.scans.map { ", \($0) scans" } ?? "") + (i.valid ? "" : ", INVALID") + "\n" }
        }
        if let cons = t.constraints, !cons.isEmpty {
            s += "\nConstraints\n"
            for c in cons { s += "  \(c.name): \(c.definition)\n" }
        }
        let f = findings(t, now: now)
        if !f.isEmpty { s += "\nTo look at\n" + f.map { "  - \($0.text)" }.joined(separator: "\n") + "\n" }
        return s
    }
}

extension PostgresDirect {
    /// `schema.table` as a regclass literal: both parts quoted as identifiers, then as a string.
    static func regclassLiteral(schema: String, table: String) -> String {
        RoleAdmin.quoteLiteral(RoleAdmin.quoteIdent(schema) + "." + RoleAdmin.quoteIdent(table))
    }

    static func tableDetail(_ db: DirectDatabase, password: String, schema: String, table: String) async throws -> PGTableDetail {
        try await withConnection(db, password: password) { conn in
            _ = try? await rows(conn, "SET lock_timeout = '2s'")
            let rel = regclassLiteral(schema: schema, table: table)
            guard let head = try await rows(conn, """
            SELECT c.oid::int8 AS oid, c.relkind::text AS kind, pg_get_userbyid(c.relowner)::text AS owner, c.reltuples::float8 AS tuples,
                   age(c.relfrozenxid)::int8 AS xage, c.reloptions::text[] AS opts, c.relispartition AS ispart,
                   (SELECT pn.nspname || '.' || pc.relname FROM pg_inherits i JOIN pg_class pc ON pc.oid = i.inhparent JOIN pg_namespace pn ON pn.oid = pc.relnamespace
                     WHERE i.inhrelid = c.oid) AS parent
              FROM pg_class c WHERE c.oid = to_regclass(\(rel))
            """).first, let oid = try? head["oid"].decode(Int64.self) else {
                throw BackendError.invalid("The table \(schema).\(table) does not exist (any more).")
            }
            let kindCode = (try? head["kind"].decode(String.self)) ?? "r"
            let kind = kindCode == "p" ? "partitioned table" : kindCode == "m" ? "materialized view" : kindCode == "r" ? "table" : "relation"
            let tuples = (try? head["tuples"].decode(Double?.self)) ?? nil

            // sizes: the size functions need a lock, so each one stands alone and a lock timeout only drops that number
            func size(_ expr: String) async -> Int64? {
                (try? await rows(conn, "SELECT \(expr)::int8 AS b").first).flatMap { try? $0["b"].decode(Int64?.self) } ?? nil
            }
            let heap = await size("pg_relation_size(\(oid)::oid)")
            let idxBytes = await size("pg_indexes_size(\(oid)::oid)")
            let total = await size("pg_total_relation_size(\(oid)::oid)")
            let toast = await size("COALESCE((SELECT pg_total_relation_size(reltoastrelid) FROM pg_class WHERE oid = \(oid)::oid AND reltoastrelid <> 0), 0)")

            let columns: [PGColumn]? = (try? await rows(conn, """
            SELECT a.attnum::int4 AS n, a.attname::text AS name, format_type(a.atttypid, a.atttypmod) AS type, a.attnotnull AS nn, pg_get_expr(d.adbin, d.adrelid) AS dflt
              FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
             WHERE a.attrelid = \(oid)::oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
            """))?.compactMap { r in
                guard let n = try? r["n"].decode(Int.self), let name = try? r["name"].decode(String.self), let type = try? r["type"].decode(String.self) else { return nil }
                return PGColumn(position: n, name: name, type: type, notNull: (try? r["nn"].decode(Bool.self)) ?? false, defaultExpr: (try? r["dflt"].decode(String?.self)) ?? nil)
            }

            let indexes: [PGTableIndex]? = (try? await rows(conn, """
            SELECT ic.relname::text AS name, pg_get_indexdef(i.indexrelid) AS def, pg_relation_size(i.indexrelid)::int8 AS bytes, s.idx_scan::int8 AS scans,
                   i.indisprimary AS pk, i.indisunique AS uq, i.indisvalid AS valid
              FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid LEFT JOIN pg_stat_all_indexes s ON s.indexrelid = i.indexrelid
             WHERE i.indrelid = \(oid)::oid ORDER BY i.indisprimary DESC, ic.relname
            """))?.compactMap { r in
                guard let name = try? r["name"].decode(String.self), let def = try? r["def"].decode(String.self) else { return nil }
                return PGTableIndex(name: name, definition: def, bytes: (try? r["bytes"].decode(Int64.self)) ?? 0, scans: (try? r["scans"].decode(Int64?.self)) ?? nil,
                                    primary: (try? r["pk"].decode(Bool.self)) ?? false, unique: (try? r["uq"].decode(Bool.self)) ?? false, valid: (try? r["valid"].decode(Bool.self)) ?? true)
            }

            let constraints: [PGConstraint]? = (try? await rows(conn, """
            SELECT conname::text AS name, contype::text AS kind, pg_get_constraintdef(oid) AS def FROM pg_constraint
             WHERE conrelid = \(oid)::oid ORDER BY CASE contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 WHEN 'f' THEN 2 ELSE 3 END, conname
            """))?.compactMap { r in
                guard let name = try? r["name"].decode(String.self), let k = try? r["kind"].decode(String.self), let def = try? r["def"].decode(String.self) else { return nil }
                return PGConstraint(name: name, kind: PGConstraint.kindName(k), definition: def)
            }

            var use: PGTableUse?
            if let r = (try? await rows(conn, """
            SELECT n_live_tup::int8 AS live, n_dead_tup::int8 AS dead, seq_scan::int8 AS seq, idx_scan::int8 AS idx, n_tup_ins::int8 AS ins, n_tup_upd::int8 AS upd,
                   n_tup_del::int8 AS del, n_tup_hot_upd::int8 AS hot, last_vacuum AS lv, last_autovacuum AS lav, last_analyze AS la, last_autoanalyze AS laa,
                   n_mod_since_analyze::int8 AS mods
              FROM pg_stat_all_tables WHERE relid = \(oid)::oid
            """))?.first {
                func n(_ k: String) -> Int64? { (try? r[k].decode(Int64?.self)) ?? nil }
                func d(_ k: String) -> Date? { (try? r[k].decode(Date?.self)) ?? nil }
                use = PGTableUse(live: n("live"), dead: n("dead"), seqScans: n("seq"), idxScans: n("idx"), inserts: n("ins"), updates: n("upd"), deletes: n("del"), hotUpdates: n("hot"),
                                 lastVacuum: d("lv"), lastAutovacuum: d("lav"), lastAnalyze: d("la"), lastAutoanalyze: d("laa"), modsSinceAnalyze: n("mods"))
            }
            let opts = ((try? head["opts"].decode([String]?.self)) ?? nil) ?? []
            return PGTableDetail(schema: schema, name: table, kind: kind, owner: (try? head["owner"].decode(String?.self)) ?? nil,
                                 estimatedRows: tuples.flatMap { $0 >= 0 ? Int64($0) : nil }, heapBytes: heap, indexBytes: idxBytes, toastBytes: toast, totalBytes: total,
                                 xidAge: (try? head["xage"].decode(Int64?.self)) ?? nil, options: opts, partitionOf: (try? head["parent"].decode(String?.self)) ?? nil,
                                 columns: columns, indexes: indexes, constraints: constraints, use: use)
        }
    }
}
