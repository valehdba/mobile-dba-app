import Foundation
import PostgresNIO

// F49: what holds back vacuum. Dead rows can only be removed when no transaction could still see them, and that horizon (the oldest "xmin") is held back by
// an old open transaction, a prepared transaction nobody finished, a replication slot that keeps its position, or a standby that asks the primary to keep
// rows for it (hot_standby_feedback). When tables bloat although autovacuum runs, or the transaction ID age keeps growing, this is where to look.
// PostgreSQL only. Read-only: for a prepared transaction the statement is shown to copy, never run.

enum XminHolderKind: String, Sendable { case backend, prepared, slot, standby }

struct XminHolder: Identifiable, Equatable, Sendable {
    let kind: XminHolderKind
    let title: String               // "pid 123 (alice)", "prepared transaction 'tx1'", "slot s1", "standby st1"
    let detail: String?             // the state and the start of the query, the database, ...
    let xminAge: Int64?             // how many transactions old the horizon it holds is
    let seconds: Double?            // how long the transaction has been open (backends and prepared transactions)
    let idleInTransaction: Bool
    let active: Bool?               // slots
    let statement: String?          // ROLLBACK PREPARED '...' to copy (never run)
    var id: String { "\(kind.rawValue):\(title)" }
}

struct XminReport: Equatable, Sendable {
    let holders: [XminHolder]       // oldest horizon first
    let limited: Bool               // this user cannot see other users' sessions: backends may be missing
    let preparedAllowed: Bool       // max_prepared_transactions > 0
}

enum XminRules {
    /// What needs attention, worst first. Pure.
    static func findings(_ r: XminReport) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for h in r.holders {
            let age = h.xminAge ?? 0
            let ageText = h.xminAge.map { " It holds back cleanup of \(XIDForecast.age($0)) transactions." } ?? ""
            switch h.kind {
            case .prepared:
                if let s = h.seconds, s >= 3600 {
                    out.append(HealthIssue(severity: s >= 86_400 ? .critical : .warning,
                                           text: "\(h.title) has been waiting \(OracleHealth.duration(s)): nothing finishes it by itself, and until it is committed or rolled back it keeps dead rows alive and blocks freezing.\(ageText)"))
                }
            case .backend:
                guard let s = h.seconds else { continue }
                if h.idleInTransaction, s >= 900 {
                    out.append(HealthIssue(severity: s >= 3600 ? .critical : .warning,
                                           text: "\(h.title) has been idle in a transaction for \(OracleHealth.duration(s)) and holds back vacuum.\(ageText)"))
                } else if s >= 4 * 3600 {
                    out.append(HealthIssue(severity: .warning, text: "\(h.title) has had a transaction open for \(OracleHealth.duration(s)), which keeps dead rows alive.\(ageText)"))
                }
            case .slot:
                if age >= 100_000_000 { out.append(HealthIssue(severity: .critical, text: "\(h.title) holds a position \(XIDForecast.age(age)) transactions back" + (h.active == false ? " and nobody is reading it." : "."))) }
                else if age >= 10_000_000 { out.append(HealthIssue(severity: .warning, text: "\(h.title) holds a position \(XIDForecast.age(age)) transactions back" + (h.active == false ? " and nobody is reading it." : "."))) }
            case .standby:
                if age >= 100_000_000 { out.append(HealthIssue(severity: .critical, text: "\(h.title) keeps rows for \(XIDForecast.age(age)) transactions (hot_standby_feedback): a long query there, or a stuck standby, holds the primary's vacuum back.")) }
                else if age >= 10_000_000 { out.append(HealthIssue(severity: .warning, text: "\(h.title) keeps rows for \(XIDForecast.age(age)) transactions (hot_standby_feedback).")) }
            }
        }
        if let worst = r.holders.compactMap(\.xminAge).max(), worst >= 1_000_000_000 {
            out.append(HealthIssue(severity: .critical, text: "The oldest horizon is \(XIDForecast.age(worst)) transactions old: close to the 2,100 million wraparound limit."))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static let xminBackendsSQL = """
    SELECT pid::int8 AS pid, usename::text AS usr, datname::text AS db, state::text AS state, application_name::text AS app,
           EXTRACT(EPOCH FROM now() - xact_start)::float8 AS secs,
           greatest(age(backend_xmin), age(backend_xid))::int8 AS xage, left(regexp_replace(query, '\\s+', ' ', 'g'), 160) AS q
      FROM pg_stat_activity
     WHERE (backend_xmin IS NOT NULL OR backend_xid IS NOT NULL) AND pid <> pg_backend_pid() AND backend_type = 'client backend'
     ORDER BY greatest(age(backend_xmin), age(backend_xid)) DESC NULLS LAST LIMIT 10
    """
    static let xminPreparedSQL = """
    SELECT gid::text AS gid, owner::text AS owner, database::text AS db, EXTRACT(EPOCH FROM now() - prepared)::float8 AS secs, age(transaction)::int8 AS xage
      FROM pg_prepared_xacts ORDER BY prepared LIMIT 10
    """
    static let xminSlotsSQL = """
    SELECT slot_name::text AS name, slot_type::text AS type, active, greatest(age(xmin), age(catalog_xmin))::int8 AS xage
      FROM pg_replication_slots WHERE xmin IS NOT NULL OR catalog_xmin IS NOT NULL ORDER BY greatest(age(xmin), age(catalog_xmin)) DESC NULLS LAST LIMIT 10
    """
    static let xminStandbysSQL = """
    SELECT coalesce(nullif(application_name, ''), client_addr::text, 'standby')::text AS name, age(backend_xmin)::int8 AS xage
      FROM pg_stat_replication WHERE backend_xmin IS NOT NULL ORDER BY age(backend_xmin) DESC LIMIT 10
    """

    static func xminReport(_ db: DirectDatabase, password: String) async throws -> XminReport {
        try await withConnection(db, password: password) { conn in
            var holders: [XminHolder] = []
            for r in (try? await rows(conn, xminBackendsSQL)) ?? [] {
                guard let pid = try? r["pid"].decode(Int64.self) else { continue }
                let usr = (try? r["usr"].decode(String?.self)) ?? nil, state = ((try? r["state"].decode(String?.self)) ?? nil) ?? "?"
                let q = ((try? r["q"].decode(String?.self)) ?? nil) ?? ""
                holders.append(XminHolder(kind: .backend, title: "Session \(pid)" + (usr.map { " (\($0))" } ?? ""),
                                          detail: state + (q.isEmpty ? "" : " · " + q), xminAge: (try? r["xage"].decode(Int64?.self)) ?? nil,
                                          seconds: (try? r["secs"].decode(Double?.self)) ?? nil, idleInTransaction: state.hasPrefix("idle in transaction"), active: nil, statement: nil))
            }
            for r in (try? await rows(conn, xminPreparedSQL)) ?? [] {
                guard let gid = try? r["gid"].decode(String.self) else { continue }
                let owner = ((try? r["owner"].decode(String?.self)) ?? nil) ?? "?", dbn = ((try? r["db"].decode(String?.self)) ?? nil) ?? "?"
                holders.append(XminHolder(kind: .prepared, title: "Prepared transaction \(RoleAdmin.quoteLiteral(gid))", detail: "owner \(owner) · database \(dbn)",
                                          xminAge: (try? r["xage"].decode(Int64?.self)) ?? nil, seconds: (try? r["secs"].decode(Double?.self)) ?? nil, idleInTransaction: false, active: nil,
                                          statement: "ROLLBACK PREPARED \(RoleAdmin.quoteLiteral(gid));"))
            }
            for r in (try? await rows(conn, xminSlotsSQL)) ?? [] {
                guard let name = try? r["name"].decode(String.self) else { continue }
                holders.append(XminHolder(kind: .slot, title: "Replication slot \(name)", detail: ((try? r["type"].decode(String?.self)) ?? nil).map { "\($0) slot" },
                                          xminAge: (try? r["xage"].decode(Int64?.self)) ?? nil, seconds: nil, idleInTransaction: false, active: (try? r["active"].decode(Bool?.self)) ?? nil, statement: nil))
            }
            for r in (try? await rows(conn, xminStandbysSQL)) ?? [] {
                guard let name = try? r["name"].decode(String.self) else { continue }
                holders.append(XminHolder(kind: .standby, title: "Standby \(name)", detail: "hot_standby_feedback", xminAge: (try? r["xage"].decode(Int64?.self)) ?? nil,
                                          seconds: nil, idleInTransaction: false, active: nil, statement: nil))
            }
            let limited = ((try? await rows(conn, "SELECT NOT (rolsuper OR pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')) AS l FROM pg_roles WHERE rolname = current_user").first?["l"].decode(Bool.self)) ?? false)
            let prep = (try? await rows(conn, "SELECT current_setting('max_prepared_transactions')::int > 0 AS p").first?["p"].decode(Bool.self)) ?? true
            holders.sort { ($0.xminAge ?? -1) > ($1.xminAge ?? -1) }
            return XminReport(holders: holders, limited: limited, preparedAllowed: prep)
        }
    }
}
