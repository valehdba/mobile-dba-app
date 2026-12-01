import Foundation
import OracleNIO
import PostgresNIO

// F8: the execution plan of a statement, without running it. PostgreSQL: EXPLAIN (never ANALYZE) inside a read-only transaction that is rolled back.
// Oracle: DBMS_XPLAN.DISPLAY_CURSOR for a SQL_ID that is still in the shared pool.

enum PlanRules {
    enum Prepared: Equatable {
        case ok(sql: String, hasParameters: Bool)
        case refused(String)
    }

    private static let allowed: Set<String> = ["select", "with", "insert", "update", "delete", "merge", "values", "table"]

    /// What may be sent to EXPLAIN: one statement, of a kind EXPLAIN understands. EXPLAIN without ANALYZE never runs it; this also keeps anything
    /// else (a second statement, EXPLAIN ANALYZE typed into the text) from reaching the server.
    static func prepare(_ text: String) -> Prepared {
        var sql = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while sql.hasSuffix(";") { sql.removeLast(); sql = sql.trimmingCharacters(in: .whitespacesAndNewlines) }
        if sql.isEmpty { return .refused("There is no statement text to explain.") }
        if sql.contains(";") { return .refused("The text holds more than one statement (or a semicolon inside a literal). Only a single statement is explained.") }
        let first = sql.prefix { $0.isLetter }.lowercased()
        if first == "explain" { return .refused("This is already an EXPLAIN.") }
        if !allowed.contains(first) { return .refused("Only SELECT, INSERT, UPDATE, DELETE, MERGE and WITH statements can be explained.") }
        return .ok(sql: sql, hasParameters: hasParameter(sql))
    }

    /// `$1`, `$2` ... outside nothing fancy: a dollar followed by digits.
    static func hasParameter(_ sql: String) -> Bool {
        var prevDollar = false
        for ch in sql {
            if prevDollar, ch.isNumber { return true }
            prevDollar = ch == "$"
        }
        return false
    }

    /// A SQL_ID is 13 lowercase letters and digits; anything else never reaches a query.
    static func isSQLID(_ s: String) -> Bool { s.count == 13 && s.allSatisfy { $0.isNumber || ($0.isLetter && $0.isASCII) } }

    /// Things worth a second look in a plan (PostgreSQL or Oracle wording).
    static func notes(_ lines: [String]) -> [String] {
        var out: [String] = []
        let seq = lines.filter { $0.contains("Seq Scan on") }
        for l in seq.prefix(3) {
            let table = l.components(separatedBy: "Seq Scan on ").last?.split(separator: " ").first.map(String.init) ?? "a table"
            out.append("Sequential scan of \(table): fine for small tables, a missing index for big ones.")
        }
        if seq.count > 3 { out.append("\(seq.count - 3) more sequential scans.") }
        let full = lines.filter { $0.contains("TABLE ACCESS FULL") }
        for l in full.prefix(3) {
            let table = l.split(separator: "|").dropFirst(2).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "a table"
            out.append("Full table scan of \(table): fine for small tables, a missing index for big ones.")
        }
        if lines.contains(where: { $0.contains("Nested Loop") }) && lines.contains(where: { $0.contains("Seq Scan") }) {
            out.append("A nested loop over a sequential scan can be slow when the outer side is large.")
        }
        if lines.contains(where: { $0.contains("MERGE JOIN CARTESIAN") }) { out.append("A Cartesian join: every row meets every row. Usually a missing join condition.") }
        return out
    }
}

enum ExecutionPlan {
    struct Plan: Sendable {
        let lines: [String]
        let notes: [String]
        let source: String       // "EXPLAIN" or "DBMS_XPLAN"
    }

    static func postgres(_ db: DirectDatabase, password: String, statement: String) async throws -> Plan {
        let sql: String, hasParams: Bool
        switch PlanRules.prepare(statement) {
        case let .ok(text, params): sql = text; hasParams = params
        case let .refused(why): throw BackendError.invalid(why)
        }
        return try await PostgresDirect.withConnection(db, password: password) { conn in
            let version = (try? await PostgresDirect.rows(conn, "SELECT current_setting('server_version_num')::int AS v").first?["v"].decode(Int.self)) ?? 0
            var options = "VERBOSE false, COSTS true"
            if hasParams {
                guard version >= 160_000 else {
                    throw BackendError.invalid("This statement has parameters ($1, $2 ...), which need PostgreSQL 16 or newer to be explained without values.")
                }
                options += ", GENERIC_PLAN true"
            }
            // The extended protocol cannot send a statement with $1 parameters without values, so EXPLAIN runs inside a DO block (a utility
            // statement, no parameters at the protocol level) and the plan comes back as the text of a deliberate error that is rolled back.
            func freshTag(_ base: String) -> String {
                var tag = "$\(base)$"
                while sql.contains(tag) { tag = "$\(base)\(Int.random(in: 100 ... 999_999))$" }
                return tag
            }
            let outer = freshTag("mdbaouter"), inner = freshTag("mdbainner")
            let block = """
            DO \(outer)
            DECLARE r text; t text := '';
            BEGIN
              FOR r IN EXECUTE \(inner)EXPLAIN (\(options)) \(sql)\(inner) LOOP t := t || r || E'\\n'; END LOOP;
              RAISE EXCEPTION USING ERRCODE = 'MD001', MESSAGE = t;
            END
            \(outer)
            """
            _ = try await PostgresDirect.rows(conn, "BEGIN READ ONLY")
            do {
                _ = try await PostgresDirect.rows(conn, block)
                _ = try? await PostgresDirect.rows(conn, "ROLLBACK")
                throw BackendError.invalid("PostgreSQL returned no plan.")
            } catch let e as PSQLError {
                _ = try? await PostgresDirect.rows(conn, "ROLLBACK")
                let msg = e.serverInfo?[.message] ?? ""
                if e.serverInfo?[.sqlState] == "MD001" {
                    let lines = msg.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                    return Plan(lines: lines, notes: PlanRules.notes(lines), source: "EXPLAIN (not executed)")
                }
                throw BackendError.invalid("PostgreSQL could not explain it: \(msg). A statement cut short by the server's text limit cannot be explained.")
            } catch {
                _ = try? await PostgresDirect.rows(conn, "ROLLBACK")
                throw error
            }
        }
    }

    static func oracle(_ db: DirectDatabase, password: String, sqlId: String) async throws -> Plan {
        guard PlanRules.isSQLID(sqlId) else { throw BackendError.invalid("That is not an Oracle SQL_ID.") }
        do {
            return try await OracleDirect.withConnection(db, password: password) { conn in
                let rows = try await OracleDirect.rows(conn, "SELECT plan_table_output AS LINE FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('\(sqlId)', NULL, 'TYPICAL'))")
                let lines = rows.compactMap { try? $0["LINE"].decode(String?.self) ?? nil }
                if lines.contains(where: { $0.contains("cannot be found") || $0.contains("Could not find") }) || lines.isEmpty {
                    throw BackendError.invalid("This statement is no longer in Oracle's shared pool, so its plan is gone. Run it again, or look at it in AWR.")
                }
                return Plan(lines: lines, notes: PlanRules.notes(lines), source: "DBMS_XPLAN.DISPLAY_CURSOR (not executed)")
            }
        } catch {
            if OracleDirect.isMissingPrivilege(error) {
                throw BackendError.privilege("This Oracle user cannot read the plan. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;")
            }
            throw error
        }
    }
}
