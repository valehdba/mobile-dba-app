import Foundation
import PostgresNIO

// F51: logical replication of a PostgreSQL database: the publications it offers, the subscriptions it follows, and the logical slots that keep WAL for a
// subscriber. A subscription that is disabled, has no apply worker, is stuck copying a table, has stopped with an error, or falls behind is a copy that is
// quietly going stale; a slot nobody reads keeps WAL until the disk is full. Read-only. The connection string of a subscription is shown with its password
// removed (and only when the user may read it).

struct PGPublication: Identifiable, Equatable, Sendable {
    let name: String
    let allTables: Bool
    let tables: Int
    let events: String              // "insert, update, delete, truncate"
    var id: String { name }
}

struct PGSubscription: Identifiable, Equatable, Sendable {
    let name: String
    let enabled: Bool
    let publications: [String]
    let slot: String?
    let connection: String?         // without the password; nil when this user may not read it
    let tablesTotal: Int
    let tablesReady: Int            // state "ready" (r)
    let workerRunning: Bool
    let receiptAgeSeconds: Double?  // since the last message from the publisher
    let applyErrors: Int64?         // PostgreSQL 15 and later
    let syncErrors: Int64?
    var id: String { name }
}

struct PGLogicalSlot: Identifiable, Equatable, Sendable {
    let name: String
    let plugin: String?
    let active: Bool
    let retainedBytes: Int64?
    let flushLagBytes: Int64?
    let walStatus: String?
    var id: String { name }
}

struct LogicalReport: Equatable, Sendable {
    let publications: [PGPublication]
    let subscriptions: [PGSubscription]
    let slots: [PGLogicalSlot]
    let isStandby: Bool
}

enum LogicalRules {
    /// `host=db port=5432 user=repl password=secret dbname=x` without the password (and without any value that might hold one).
    static func hidePassword(_ conninfo: String) -> String {
        // key=value pairs; a value may be 'quoted with \' escapes'
        var out: [String] = []
        var rest = Substring(conninfo)
        while let eq = rest.firstIndex(of: "=") {
            let key = rest[rest.startIndex ..< eq].trimmingCharacters(in: .whitespaces)
            var i = rest.index(after: eq)
            while i < rest.endIndex, rest[i] == " " { i = rest.index(after: i) }
            var value = ""
            if i < rest.endIndex, rest[i] == "'" {
                i = rest.index(after: i)
                while i < rest.endIndex, rest[i] != "'" { if rest[i] == "\\", rest.index(after: i) < rest.endIndex { i = rest.index(after: i) }; value.append(rest[i]); i = rest.index(after: i) }
                if i < rest.endIndex { i = rest.index(after: i) }
            } else {
                while i < rest.endIndex, !rest[i].isWhitespace { value.append(rest[i]); i = rest.index(after: i) }
            }
            if !["password", "passfile", "sslpassword", "sslkey"].contains(key.lowercased()) { out.append(value.contains(" ") || value.isEmpty ? "\(key)='\(value)'" : "\(key)=\(value)") }
            rest = rest[i...]
        }
        return out.joined(separator: " ")
    }

    /// What needs attention, worst first. Pure.
    static func findings(_ r: LogicalReport, limits: AlertLimits = .standard) -> [HealthIssue] {
        let l = limits.clamped
        var out: [HealthIssue] = []
        for s in r.subscriptions {
            if !s.enabled {
                out.append(HealthIssue(severity: .warning, text: "Subscription \(s.name) is disabled: nothing is replicated through it."))
                continue
            }
            if !s.workerRunning {
                out.append(HealthIssue(severity: .critical, text: "Subscription \(s.name) is enabled but no apply worker is running: the copy is not being updated. Look in the server log (a conflict, a missing table, a lost connection)."))
            }
            if let a = s.applyErrors, a > 0 { out.append(HealthIssue(severity: .critical, text: "Subscription \(s.name) has stopped on an error \(a) time\(a == 1 ? "" : "s") while applying changes. See the server log for the row or table.")) }
            if let e = s.syncErrors, e > 0 { out.append(HealthIssue(severity: .critical, text: "Subscription \(s.name) failed \(e) time\(e == 1 ? "" : "s") while copying a table at the start.")) }
            if s.tablesTotal > s.tablesReady {
                out.append(HealthIssue(severity: .warning, text: "Subscription \(s.name): \(s.tablesTotal - s.tablesReady) of \(s.tablesTotal) tables are not ready yet (still copying or synchronizing)."))
            }
            if s.workerRunning, let age = s.receiptAgeSeconds, age >= Double(l.lagWarnSeconds) {
                out.append(HealthIssue(severity: age >= Double(l.lagCriticalSeconds) ? .critical : .warning,
                                       text: "Subscription \(s.name) has heard nothing from the publisher for \(OracleHealth.duration(age)): the connection is stuck or the publisher is down."))
            }
        }
        for sl in r.slots {
            if sl.walStatus == "lost" { out.append(HealthIssue(severity: .critical, text: "Logical slot \(sl.name) has lost WAL: its subscriber must be rebuilt.")); continue }
            if let b = sl.retainedBytes {
                let gib = Double(b) / 1_073_741_824
                if gib >= Double(l.slotWarnGiB) {
                    out.append(HealthIssue(severity: gib >= Double(l.slotCriticalGiB) ? .critical : .warning,
                                           text: "Logical slot \(sl.name) keeps \(formatBytes(b)) of WAL back" + (sl.active ? " (its subscriber is connected but behind)." : " and nobody is reading it: pg_wal grows until the disk is full.")))
                }
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static func logicalReport(_ db: DirectDatabase, password: String) async throws -> LogicalReport {
        try await withConnection(db, password: password) { conn in await logicalReport(on: conn) }
    }

    /// Everything the logical replication screen shows, on an open connection (every query stands on its own: what cannot be read is left out).
    static func logicalReport(on conn: PostgresConnection) async -> LogicalReport {
        let conn = conn
        return await {
            let standby = (try? await rows(conn, "SELECT pg_is_in_recovery() AS r").first?["r"].decode(Bool.self)) ?? false
            let pubs: [PGPublication] = ((try? await rows(conn, """
            SELECT p.pubname::text AS name, p.puballtables AS alltables, p.pubinsert AS i, p.pubupdate AS u, p.pubdelete AS d, p.pubtruncate AS t,
                   (SELECT count(*) FROM pg_publication_tables x WHERE x.pubname = p.pubname)::int AS tables
              FROM pg_publication p ORDER BY 1
            """)) ?? []).compactMap { r in
                guard let n = try? r["name"].decode(String.self) else { return nil }
                let ev = [("insert", "i"), ("update", "u"), ("delete", "d"), ("truncate", "t")].filter { ((try? r[$0.1].decode(Bool.self)) ?? false) }.map(\.0)
                return PGPublication(name: n, allTables: (try? r["alltables"].decode(Bool.self)) ?? false, tables: (try? r["tables"].decode(Int.self)) ?? 0, events: ev.joined(separator: ", "))
            }
            // the connection string: readable by superusers (and those granted it); everyone else gets the rest
            var conninfo: [String: String] = [:]
            if let rs = try? await rows(conn, "SELECT subname::text AS n, subconninfo AS c FROM pg_subscription WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())") {
                for r in rs { if let n = try? r["n"].decode(String.self), let c = try? r["c"].decode(String.self) { conninfo[n] = LogicalRules.hidePassword(c) } }
            }
            var workers: [String: (running: Bool, age: Double?)] = [:]
            for r in (try? await rows(conn, "SELECT subname::text AS n, pid, EXTRACT(EPOCH FROM now() - last_msg_receipt_time)::float8 AS age FROM pg_stat_subscription WHERE relid IS NULL")) ?? [] {
                guard let n = try? r["n"].decode(String.self) else { continue }
                let running = ((try? r["pid"].decode(Int?.self)) ?? nil) != nil
                let age = (try? r["age"].decode(Double?.self)) ?? nil
                let old = workers[n]
                workers[n] = (running || (old?.running ?? false), [old?.age, age].compactMap { $0 }.min())
            }
            var errors: [String: (Int64, Int64)] = [:]
            for r in (try? await rows(conn, "SELECT s.subname::text AS n, st.apply_error_count::int8 AS a, st.sync_error_count::int8 AS y FROM pg_stat_subscription_stats st JOIN pg_subscription s ON s.oid = st.subid")) ?? [] {
                if let n = try? r["n"].decode(String.self) { errors[n] = ((try? r["a"].decode(Int64.self)) ?? 0, (try? r["y"].decode(Int64.self)) ?? 0) }
            }
            let subs: [PGSubscription] = ((try? await rows(conn, """
            SELECT s.subname::text AS name, s.subenabled AS enabled, s.subpublications::text[] AS pubs, s.subslotname::text AS slot,
                   (SELECT count(*) FROM pg_subscription_rel r WHERE r.srsubid = s.oid)::int AS total,
                   (SELECT count(*) FROM pg_subscription_rel r WHERE r.srsubid = s.oid AND r.srsubstate = 'r')::int AS ready
              FROM pg_subscription s WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) ORDER BY 1
            """)) ?? []).compactMap { r in
                guard let n = try? r["name"].decode(String.self) else { return nil }
                return PGSubscription(name: n, enabled: (try? r["enabled"].decode(Bool.self)) ?? true, publications: (try? r["pubs"].decode([String].self)) ?? [],
                                      slot: (try? r["slot"].decode(String?.self)) ?? nil, connection: conninfo[n], tablesTotal: (try? r["total"].decode(Int.self)) ?? 0,
                                      tablesReady: (try? r["ready"].decode(Int.self)) ?? 0, workerRunning: workers[n]?.running ?? false, receiptAgeSeconds: workers[n]?.age,
                                      applyErrors: errors[n]?.0, syncErrors: errors[n]?.1)
            }
            let slots: [PGLogicalSlot] = ((try? await rows(conn, """
            SELECT slot_name::text AS name, plugin::text AS plugin, active, wal_status::text AS wal_status,
                   CASE WHEN pg_is_in_recovery() THEN NULL ELSE pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::int8 END AS retained,
                   CASE WHEN pg_is_in_recovery() THEN NULL ELSE pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::int8 END AS lag
              FROM pg_replication_slots WHERE slot_type = 'logical' AND database = current_database() ORDER BY 1
            """)) ?? []).compactMap { r in
                guard let n = try? r["name"].decode(String.self) else { return nil }
                return PGLogicalSlot(name: n, plugin: (try? r["plugin"].decode(String?.self)) ?? nil, active: (try? r["active"].decode(Bool.self)) ?? false,
                                     retainedBytes: (try? r["retained"].decode(Int64?.self)) ?? nil, flushLagBytes: (try? r["lag"].decode(Int64?.self)) ?? nil,
                                     walStatus: (try? r["wal_status"].decode(String?.self)) ?? nil)
            }
            return LogicalReport(publications: pubs, subscriptions: subs, slots: slots, isStandby: standby)
        }()
    }
}
