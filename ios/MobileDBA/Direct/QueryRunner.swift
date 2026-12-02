import Foundation
import PostgresNIO

// F22: the read-only query runner (PostgreSQL). Three layers, see FEATURES.md "F22 Query runner: design":
//  1. QueryCheck: the phone refuses anything that is not one plain read statement;
//  2. BEGIN READ ONLY: the server itself refuses writes, and the transaction is always rolled back;
//  3. limits: a statement timeout, a lock timeout, and a row cap (one row more than the cap is fetched from a cursor).
// It is NOT a security boundary against the database user's own rights: connect with a read-only role.

// MARK: - 1. the statement check

enum QueryCheck {
    enum Kind: Equatable, Sendable { case select, show, explain }

    struct Accepted: Equatable, Sendable {
        let kind: Kind
        let sql: String          // what the user typed, without trailing semicolons
    }

    struct Refusal: Error, Equatable, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static let maxLength = 10_000

    private static let startWords: Set<String> = ["select", "with", "values", "table", "show", "explain"]
    /// Words that write or lock, refused anywhere outside strings, comments and quoted names. (DDL words cannot appear inside a SELECT, and a
    /// statement must start with a read word, so they need no list: a column called "comment" stays usable.)
    private static let writeWords: Set<String> = ["insert", "update", "delete", "merge", "into"]
    private static let lockWords: Set<String> = ["update", "share", "no", "key"]       // after FOR

    /// Functions that act outside the transaction (a read-only transaction does not stop them) or that change state. Matched on the name
    /// as written, with or without a schema and in quotes. A deny list cannot be complete: the database role is the real protection.
    private static let deniedFunctionPrefixes = [
        "pg_terminate_backend", "pg_cancel_backend", "pg_reload_conf", "pg_rotate_logfile", "pg_switch_wal", "pg_switch_xlog",
        "pg_create_", "pg_drop_", "pg_promote", "pg_backup_", "pg_start_backup", "pg_stop_backup", "pg_advisory_", "pg_try_advisory",
        "pg_notify", "pg_logical_emit_message", "pg_replication_origin_", "pg_wal_replay_", "pg_import_system_collations",
        "pg_read_file", "pg_read_binary_file", "pg_stat_reset", "pg_clear_", "pg_set_", "pg_sleep_for_update",
        "set_config", "nextval", "setval", "lo_", "lowrite", "dblink", "txid_", "pg_ls_dir", "pg_stat_file",
    ]

    private struct Token { let text: String; let quoted: Bool }

    static func check(_ raw: String) -> Result<Accepted, Refusal> {
        let trimmedEnd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEnd.isEmpty { return .failure(Refusal(reason: "Type a query first.")) }
        if raw.count > maxLength { return .failure(Refusal(reason: "The query is longer than \(maxLength.formatted()) characters.")) }

        var tokens: [Token] = []
        var firstSemicolon: String.Index?
        var contentAfterSemicolon = false
        let chars = Array(raw)
        var i = 0
        func isWordStart(_ c: Character) -> Bool { c == "_" || c.isLetter }
        func isWordPart(_ c: Character) -> Bool { c == "_" || c == "$" || c.isLetter || c.isNumber }
        func noteContent() { if firstSemicolon != nil { contentAfterSemicolon = true } }

        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c == "-", i + 1 < chars.count, chars[i + 1] == "-" {                        // -- comment
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {                       // /* comment */, which nests in PostgreSQL
                var depth = 1; i += 2
                while i < chars.count, depth > 0 {
                    if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" { depth += 1; i += 2 }
                    else if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                if depth > 0 { return .failure(Refusal(reason: "A /* comment is not closed.")) }
                continue
            }
            if c == ";" {
                if firstSemicolon == nil { firstSemicolon = raw.startIndex }      // only that there was one matters
                i += 1; continue
            }
            noteContent()
            if c == "'" {                                                                   // string; E'...' also treats backslash as an escape
                let escapeString = i > 0 && (chars[i - 1] == "e" || chars[i - 1] == "E") && (i < 2 || !isWordPart(chars[i - 2]))
                i += 1
                var closed = false
                while i < chars.count {
                    if escapeString, chars[i] == "\\" { i += 2; continue }
                    if chars[i] == "'" {
                        if i + 1 < chars.count, chars[i + 1] == "'" { i += 2; continue }
                        i += 1; closed = true; break
                    }
                    i += 1
                }
                if !closed { return .failure(Refusal(reason: "A string is not closed.")) }
                continue
            }
            if c == "\"" {                                                                  // quoted name
                var name = ""; i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "\"" {
                        if i + 1 < chars.count, chars[i + 1] == "\"" { name.append("\""); i += 2; continue }
                        i += 1; closed = true; break
                    }
                    name.append(chars[i]); i += 1
                }
                if !closed { return .failure(Refusal(reason: "A quoted name is not closed.")) }
                tokens.append(Token(text: name.lowercased(), quoted: true))
                continue
            }
            if c == "$" {                                                                   // $tag$ ... $tag$ (but $1 is a parameter)
                var j = i + 1
                while j < chars.count, isWordPart(chars[j]), chars[j] != "$" { j += 1 }
                if j < chars.count, chars[j] == "$", !(i + 1 < j && chars[i + 1].isNumber) {
                    let tag = String(chars[i ... j])
                    var k = j + 1
                    var found = false
                    while k + tag.count <= chars.count {
                        if String(chars[k ..< k + tag.count]) == tag { i = k + tag.count; found = true; break }
                        k += 1
                    }
                    if !found { return .failure(Refusal(reason: "A $$ string is not closed.")) }
                    continue
                }
                i += 1; continue
            }
            if isWordStart(c) {
                var word = String(c); i += 1
                while i < chars.count, isWordPart(chars[i]) { word.append(chars[i]); i += 1 }
                tokens.append(Token(text: word.lowercased(), quoted: false))
                continue
            }
            i += 1                                                                          // digits, operators, brackets, dots
        }

        if contentAfterSemicolon { return .failure(Refusal(reason: "Only one statement at a time. Remove everything after the first semicolon.")) }
        guard let first = tokens.first, !first.quoted else { return .failure(Refusal(reason: "Type a query first.")) }
        guard startWords.contains(first.text) else {
            return .failure(Refusal(reason: "Only reading is allowed here: the statement must start with SELECT, WITH, VALUES, TABLE, SHOW or EXPLAIN, not \(first.text.uppercased())."))
        }

        for (n, t) in tokens.enumerated() {
            if !t.quoted {
                if writeWords.contains(t.text) {
                    return .failure(Refusal(reason: "\(t.text.uppercased()) is not allowed: this screen only reads. (If it is a column name, put it in double quotes.)"))
                }
                if t.text == "for", n + 1 < tokens.count, !tokens[n + 1].quoted, lockWords.contains(tokens[n + 1].text) {
                    return .failure(Refusal(reason: "FOR \(tokens[n + 1].text.uppercased()) takes row locks, which a reading screen must not."))
                }
                if first.text == "explain", t.text == "analyze" || t.text == "analyse" {
                    return .failure(Refusal(reason: "EXPLAIN ANALYZE runs the statement. Use plain EXPLAIN here."))
                }
            }
            if let bad = deniedFunctionPrefixes.first(where: { t.text.hasPrefix($0) }) {
                return .failure(Refusal(reason: "\(t.text) is not allowed: it acts on the server or changes state (matches \(bad)...)."))
            }
        }

        var sql = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while sql.hasSuffix(";") { sql.removeLast(); sql = sql.trimmingCharacters(in: .whitespacesAndNewlines) }
        let kind: Kind = first.text == "show" ? .show : (first.text == "explain" ? .explain : .select)
        return .success(Accepted(kind: kind, sql: sql))
    }
}

// MARK: - 3. limits, and what is sent

struct QueryLimits: Equatable, Sendable {
    static let defaultRows = 200, maxRows = 1_000
    static let defaultSeconds = 15, maxSeconds = 60
    var rows = QueryLimits.defaultRows
    var seconds = QueryLimits.defaultSeconds

    var clamped: QueryLimits {
        QueryLimits(rows: min(max(rows, 1), Self.maxRows), seconds: min(max(seconds, 1), Self.maxSeconds))
    }
}

enum QueryRun {
    static let cursor = "mdba_query"

    /// The exact statements, in order. The screen shows them, and the runner sends exactly these.
    static func statements(_ a: QueryCheck.Accepted, _ limits: QueryLimits) -> [String] {
        let l = limits.clamped
        var out = ["BEGIN READ ONLY", "SET LOCAL statement_timeout = '\(l.seconds * 1000)ms'", "SET LOCAL lock_timeout = '3000ms'"]
        switch a.kind {
        case .select:
            // every row becomes one JSON text on the server, so every column type is shown the same way; one row more than the cap tells "there is more"
            out.append("DECLARE \(cursor) NO SCROLL CURSOR FOR SELECT row_to_json(q)::text AS r FROM (\n\(a.sql)\n) q")
            out.append("FETCH FORWARD \(l.rows + 1) FROM \(cursor)")
        case .show, .explain:
            out.append(a.sql)
        }
        out.append("ROLLBACK")
        return out
    }

    /// Why a database error happened, in words that say what to do.
    static func friendly(_ message: String, _ limits: QueryLimits) -> String {
        let m = message.lowercased()
        if m.contains("statement timeout") { return "The query ran for more than \(limits.clamped.seconds) seconds and was stopped. Narrow it down (a WHERE, a smaller table) or raise the time limit." }
        if m.contains("lock timeout") { return "The query waited more than 3 seconds for a lock and was stopped." }
        if m.contains("read-only transaction") { return "The database refused it: this screen only reads, and the statement tried to write. Nothing was changed." }
        return message
    }
}

// MARK: - results

struct QueryResult: Equatable, Sendable {
    var columns: [String]
    var rows: [[String?]]         // nil is NULL
    var hasMore: Bool             // the cap was reached: there are more rows
    var cellsCut: Bool            // some value was longer than `cellLimit` and was cut
    var milliseconds: Int
    var statements: [String]

    static let cellLimit = 20_000
}

/// Row-per-JSON-object text from `row_to_json`, read in the order the columns were written. NULL is nil; a nested object or array is kept as its JSON text.
enum OrderedJSON {
    static func parseObject(_ text: String) -> [(key: String, value: String?)]? {
        let b = Array(text.utf8)
        var i = 0
        func skip() { while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x09 || b[i] == 0x0D { i += 1 } }
        func string() -> String? {
            guard i < b.count, b[i] == 0x22 else { return nil }
            let start = i; i += 1
            while i < b.count {
                if b[i] == 0x5C { i += 2; continue }
                if b[i] == 0x22 { i += 1; return try? JSONDecoder().decode(String.self, from: Data(b[start ..< i])) }
                i += 1
            }
            return nil
        }
        func rawValue() -> String? {                         // a number, true/false, or a balanced object/array
            let start = i
            if i < b.count, b[i] == 0x7B || b[i] == 0x5B {
                var depth = 0
                while i < b.count {
                    if b[i] == 0x22 { _ = string(); continue }
                    if b[i] == 0x7B || b[i] == 0x5B { depth += 1 }
                    if b[i] == 0x7D || b[i] == 0x5D { depth -= 1; if depth == 0 { i += 1; break } }
                    i += 1
                }
            } else {
                while i < b.count, b[i] != 0x2C, b[i] != 0x7D { i += 1 }
            }
            return String(decoding: b[start ..< i], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        skip()
        guard i < b.count, b[i] == 0x7B else { return nil }
        i += 1
        var out: [(key: String, value: String?)] = []
        skip()
        if i < b.count, b[i] == 0x7D { return out }
        while i < b.count {
            skip()
            guard let key = string() else { return nil }
            skip()
            guard i < b.count, b[i] == 0x3A else { return nil }
            i += 1; skip()
            if i < b.count, b[i] == 0x22 {
                guard let v = string() else { return nil }
                out.append((key, v))
            } else {
                guard let raw = rawValue() else { return nil }
                out.append((key, raw == "null" ? nil : raw))
            }
            skip()
            if i < b.count, b[i] == 0x2C { i += 1; continue }
            if i < b.count, b[i] == 0x7D { return out }
            return nil
        }
        return nil
    }
}

// MARK: - the runner

extension PostgresDirect {
    static func runReadOnly(_ db: DirectDatabase, password: String, _ accepted: QueryCheck.Accepted, limits: QueryLimits) async throws -> QueryResult {
        let l = limits.clamped
        let statements = QueryRun.statements(accepted, l)
        let started = Date()
        return try await withConnection(db, password: password) { conn in
            _ = try await rows(conn, statements[0])                      // BEGIN READ ONLY: from here on the server refuses writes
            do {
                for s in statements[1 ... 2] { _ = try await rows(conn, s) }
                var columns: [String] = []
                var data: [[String?]] = []
                var more = false, cut = false
                func clip(_ v: String?) -> String? {
                    guard let v else { return nil }
                    if v.count > QueryResult.cellLimit { cut = true; return String(v.prefix(QueryResult.cellLimit)) }
                    return v
                }
                switch accepted.kind {
                case .select:
                    _ = try await rows(conn, statements[3])              // DECLARE
                    let fetched = try await rows(conn, statements[4])    // FETCH cap + 1
                    for row in fetched {
                        let json = try row["r"].decode(String.self)
                        guard let pairs = OrderedJSON.parseObject(json) else { throw BackendError.invalid("A row came back in a form this screen cannot read.") }
                        if columns.isEmpty { columns = pairs.map(\.key) }
                        data.append(pairs.map { clip($0.value) })
                    }
                case .show, .explain:
                    for row in try await rows(conn, statements[3]) {
                        var cells: [String?] = []
                        for cell in row {
                            if columns.count < row.count { columns.append(cell.columnName) }
                            let text = (try? cell.decode(String?.self)) ?? cell.bytes.map { String(decoding: $0.readableBytesView, as: UTF8.self) }
                            cells.append(clip(text))
                        }
                        data.append(cells)
                    }
                }
                if data.count > l.rows { more = true; data.removeLast(data.count - l.rows) }
                _ = try? await rows(conn, "ROLLBACK")
                return QueryResult(columns: columns, rows: data, hasMore: more, cellsCut: cut,
                                   milliseconds: Int(Date().timeIntervalSince(started) * 1000), statements: statements)
            } catch {
                _ = try? await rows(conn, "ROLLBACK")                    // an error leaves the transaction aborted: end it
                throw BackendError.invalid(QueryRun.friendly(DirectErrors.describe(error), l))
            }
        }
    }
}
