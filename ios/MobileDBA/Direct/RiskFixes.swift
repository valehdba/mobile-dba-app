import Foundation
import PostgresNIO

// F38: fixing two of the findings of the Risks screen: an INVALID INDEX (drop it; the definition is shown so it can be built again) and an INACTIVE
// REPLICATION SLOT that keeps WAL back (drop it). Under the same switch as maintenance (`allowMaintenance`), with the same safeguards: the state is read
// again right before, the exact statement is shown, the typed name and Face ID are needed, it is recorded in the change log, and the result is read back.
//
// What makes these two different from the rest of the app: they cannot be undone. An index can be built again from its definition (shown, copyable); a
// slot cannot: what was reading it has to be re-synced. So a slot needs one more confirmation, and anything in use is refused:
//  * an index that is valid, being built right now, a primary key or behind a constraint is never dropped here;
//  * a slot that is in use (active) is never dropped here.

struct IndexFixState: Equatable, Sendable {
    let schema: String
    let name: String
    let table: String
    let definition: String
    let valid: Bool
    let ready: Bool
    let primary: Bool
    let backsConstraint: Bool
    let building: Bool               // a CREATE INDEX on its table is running: an index that is invalid while being built is not broken
    let owner: String
    let canDrop: Bool
}

struct SlotFixState: Equatable, Sendable {
    let name: String
    let type: String                 // physical or logical
    let active: Bool
    let activePid: Int?
    let database: String?
    let walStatus: String?
    let retainedBytes: Int64?
}

enum RiskFix: Equatable, Sendable {
    case dropInvalidIndex(schema: String, index: String)
    case dropSlot(name: String)
}

enum RiskFixState: Equatable, Sendable {
    case index(IndexFixState)
    case slot(SlotFixState)
}

struct RiskFixPlan: Equatable, Sendable {
    let fix: RiskFix
    let title: String
    let statement: String
    let warnings: [String]
    let confirmWord: String
    let needsAcknowledgement: Bool       // the slot: one more "I know" before it can be dropped
    let acknowledgement: String?
    let definition: String?              // the index as it was, to build it again
}

struct RiskFixOutcome: Equatable, Sendable {
    let statement: String
    let verified: Bool
    let message: String
}

enum RiskFixes {
    enum Refusal: Error, Equatable { case why(String) }

    static func plan(_ fix: RiskFix, state: RiskFixState?) -> Result<RiskFixPlan, Refusal> {
        switch (fix, state) {
        case let (.dropInvalidIndex(schema, index), s):
            guard case let .index(x)? = s else { return .failure(.why("The index \(schema).\(index) was not found: it may already be gone.")) }
            if x.building { return .failure(.why("\(x.schema).\(x.name) is being built right now (a CREATE INDEX is running on \(x.table)): it is invalid only until it finishes.")) }
            if x.valid && x.ready { return .failure(.why("\(x.schema).\(x.name) is valid: it is not a broken index, so it is not dropped here.")) }
            if x.primary { return .failure(.why("\(x.schema).\(x.name) is the primary key of \(x.table). It is not dropped from the phone.")) }
            if x.backsConstraint { return .failure(.why("\(x.schema).\(x.name) backs a constraint of \(x.table), so it cannot be dropped on its own.")) }
            if !x.canDrop { return .failure(.why("\(x.table) belongs to \(x.owner), and this user is not that role or a member of it.")) }
            let q = RoleAdmin.quoteIdent(x.schema) + "." + RoleAdmin.quoteIdent(x.name)
            var warnings = ["This cannot be undone. The planner already ignores an invalid index, so queries will not get slower, and writes to \(x.table) stop paying for it.",
                            "To build it again afterwards (the definition is shown below and can be copied): run it with CREATE INDEX CONCURRENTLY. If it was a UNIQUE index that failed because of duplicate rows, remove the duplicates first or it fails again."]
            if !x.ready { warnings.append("It is also not ready: a build that was interrupted before it finished.") }
            return .success(RiskFixPlan(fix: fix, title: "Drop invalid index \(x.schema).\(x.name)", statement: "DROP INDEX CONCURRENTLY \(q)", warnings: warnings,
                                        confirmWord: x.name, needsAcknowledgement: false, acknowledgement: nil, definition: x.definition))

        case let (.dropSlot(name), s):
            guard case let .slot(x)? = s else { return .failure(.why("The replication slot \(name) was not found: it may already be gone.")) }
            if x.active { return .failure(.why("Slot \(x.name) is in use right now\(x.activePid.map { " (process \($0))" } ?? ""). It is not dropped while something is reading it.")) }
            var warnings = ["This cannot be undone. Whatever was meant to read slot \(x.name) (a standby, a subscriber, a backup or change-capture tool) cannot continue from where it stopped: it has to be rebuilt or synchronised again."]
            if let b = x.retainedBytes, b > 0 { warnings.append("It frees about \(formatBytes(b)) of WAL that the server was keeping for it.") }
            if x.type == "logical" { warnings.append("A logical slot may belong to a subscription on another server. Dropping it behind that subscription's back breaks it: drop or disable the subscription there first.") }
            if x.walStatus == "lost" { warnings.append("Its WAL is already lost, so it cannot be used again: dropping it is the usual way to clear it.") }
            return .success(RiskFixPlan(fix: fix, title: "Drop replication slot \(x.name)", statement: "SELECT pg_drop_replication_slot(\(RoleAdmin.quoteLiteral(x.name)))", warnings: warnings,
                                        confirmWord: x.name, needsAcknowledgement: true, acknowledgement: "I know nothing needs this slot any more.", definition: nil))
        }
    }

    /// Did it happen? Read back.
    static func verified(_ fix: RiskFix, after: RiskFixState?) -> Bool { after == nil }
}

// MARK: - Queries

extension PostgresDirect {
    static func riskFixState(_ conn: PostgresConnection, _ fix: RiskFix) async throws -> RiskFixState? {
        switch fix {
        case let .dropInvalidIndex(schema, index):
            let row = try await rows(conn, """
            SELECT n.nspname::text AS schema, c.relname::text AS idx, t.relname::text AS tbl, pg_get_indexdef(i.indexrelid)::text AS def,
                   i.indisvalid AS valid, i.indisready AS ready, i.indisprimary AS pk,
                   EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid) AS backs,
                   EXISTS (SELECT 1 FROM pg_stat_progress_create_index p WHERE p.relid = i.indrelid) AS building,
                   pg_get_userbyid(t.relowner)::text AS owner, pg_has_role(current_user, t.relowner, 'USAGE') AS can_drop
              FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace
             WHERE n.nspname = \(RoleAdmin.quoteLiteral(schema)) AND c.relname = \(RoleAdmin.quoteLiteral(index))
            """).first
            guard let r = row else { return nil }
            return .index(IndexFixState(schema: try r["schema"].decode(String.self), name: try r["idx"].decode(String.self), table: try r["tbl"].decode(String.self),
                                        definition: try r["def"].decode(String.self), valid: try r["valid"].decode(Bool.self), ready: try r["ready"].decode(Bool.self),
                                        primary: try r["pk"].decode(Bool.self), backsConstraint: try r["backs"].decode(Bool.self), building: try r["building"].decode(Bool.self),
                                        owner: try r["owner"].decode(String.self), canDrop: try r["can_drop"].decode(Bool.self)))
        case let .dropSlot(name):
            let row = try await rows(conn, """
            SELECT slot_name::text AS name, slot_type::text AS type, active, active_pid::int AS pid, database::text AS db, wal_status::text AS wal_status,
                   pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END, restart_lsn)::int8 AS retained
              FROM pg_replication_slots WHERE slot_name = \(RoleAdmin.quoteLiteral(name))
            """).first
            guard let r = row else { return nil }
            return .slot(SlotFixState(name: try r["name"].decode(String.self), type: try r["type"].decode(String.self), active: try r["active"].decode(Bool.self),
                                      activePid: (try? r["pid"].decode(Int?.self)) ?? nil, database: (try? r["db"].decode(String?.self)) ?? nil,
                                      walStatus: (try? r["wal_status"].decode(String?.self)) ?? nil, retainedBytes: (try? r["retained"].decode(Int64?.self)) ?? nil))
        }
    }

    static func riskFixState(_ db: DirectDatabase, password: String, fix: RiskFix) async throws -> RiskFixState? {
        try await withConnection(db, password: password) { try await riskFixState($0, fix) }
    }

    /// Reads the state again, refuses what must not be dropped, runs the statement (its own connection, a 5 second lock timeout), reads it back.
    static func runRiskFix(_ db: DirectDatabase, password: String, plan: RiskFixPlan) async throws -> RiskFixOutcome {
        try await withConnection(db, password: password) { conn in
            if case let .failure(.why(w)) = RiskFixes.plan(plan.fix, state: try await riskFixState(conn, plan.fix)) { throw BackendError.invalid(w + " Nothing was run.") }
            _ = try await rows(conn, "SET statement_timeout = 0")
            _ = try await rows(conn, "SET lock_timeout = '5s'")
            do { _ = try await rows(conn, plan.statement) }
            catch { throw BackendError.invalid("\(DirectErrors.describe(error))\n\nFailed: \(plan.statement)") }
            let after = try await riskFixState(conn, plan.fix)
            let ok = RiskFixes.verified(plan.fix, after: after)
            return RiskFixOutcome(statement: plan.statement, verified: ok, message: ok ? "Done. It is gone." : "The statement ran without an error, but it is still there.")
        }
    }
}
