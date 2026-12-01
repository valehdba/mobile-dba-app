import Foundation

/// F10: sessions and the lock tree as plain text, for a ticket or a chat. The SQL text can hold data (literals, names), so it is left out unless asked for.
enum SnapshotText {
    static func header(name: String, kind: DBKind, what: String, count: Int, now: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let stamp = String(format: "%04d-%02d-%02d %02d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        return "\(name) · \(kind.label) · \(what) · \(stamp)\n\(count) session\(count == 1 ? "" : "s")"
    }

    /// One line for one session; the SQL on a second line only when asked for, flattened and cut.
    static func line(_ s: DBSession, includeSQL: Bool, sqlLimit: Int = 200) -> String {
        var parts = ["#\(s.id)", "\(s.user ?? "?")" + (s.database.map { "@\($0)" } ?? "")]
        if let a = s.application, !a.isEmpty { parts.append("app=\(a)") }
        if let st = s.state, !st.isEmpty { parts.append(st) }
        parts.append(s.durationText)
        if let w = s.waitEvent, !w.isEmpty { parts.append("waiting: \(w)") }
        if !s.blockedBy.isEmpty { parts.append("blocked by " + s.blockedBy.map { "#\($0)" }.joined(separator: ", ")) }
        if !s.blocking.isEmpty { parts.append("blocking \(s.blocking.count)") }
        var out = parts.joined(separator: " ")
        if includeSQL, let q = s.query, !q.isEmpty { out += "\n  SQL: " + flatten(q, limit: sqlLimit) }
        return out
    }

    static func flatten(_ sql: String, limit: Int) -> String {
        let one = sql.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return one.count > limit ? String(one.prefix(limit)) + "…" : one
    }

    static func sessions(_ rows: [DBSession], name: String, kind: DBKind, what: String, includeSQL: Bool, now: Date = Date()) -> String {
        ([header(name: name, kind: kind, what: what, count: rows.count, now: now)] + rows.map { line($0, includeSQL: includeSQL) }).joined(separator: "\n")
    }

    /// The lock tree, indented: who blocks whom.
    static func lockTree(_ roots: [LockNode], name: String, kind: DBKind, includeSQL: Bool, now: Date = Date()) -> String {
        let flat = roots.flatMap { $0.flattened() }
        var out = [header(name: name, kind: kind, what: "lock tree", count: flat.count, now: now)]
        for row in flat {
            let indent = row.depth == 0 ? "" : String(repeating: "  ", count: row.depth - 1) + "└ "
            var l = indent + line(row.node.session, includeSQL: false)
            if row.node.cycle { l += " (deadlock cycle)" }
            if row.depth == 0, row.node.descendants > 0 { l += " — holds up \(row.node.descendants), longest wait \(formatDuration(row.node.maxWaitSeconds))" }
            out.append(l)
            if includeSQL, let q = row.node.session.query, !q.isEmpty { out.append(String(repeating: "  ", count: row.depth) + "  SQL: " + flatten(q, limit: 200)) }
        }
        return out.joined(separator: "\n")
    }
}
