import Foundation

// Search and sort for the session lists. Everything happens on the phone over the sessions already fetched: no extra query, and the text typed
// is only ever compared as plain text.

enum SessionField: String, CaseIterable, Sendable {
    case user, database, application, client, state, wait, sql, id

    var label: String {
        switch self {
        case .user: return "user"
        case .database: return "database"
        case .application: return "program"
        case .client: return "client"
        case .state: return "state"
        case .wait: return "wait"
        case .sql: return "SQL"
        case .id: return "id"
        }
    }

    /// What can be typed before a colon.
    static func named(_ prefix: String) -> SessionField? {
        switch prefix.lowercased() {
        case "user": return .user
        case "db", "database": return .database
        case "app", "program", "application": return .application
        case "client", "host": return .client
        case "state", "status": return .state
        case "wait", "event": return .wait
        case "sql", "query": return .sql
        case "id", "pid", "sid": return .id
        default: return nil
        }
    }

    func value(of s: DBSession) -> String? {
        switch self {
        case .user: return s.user
        case .database: return s.database
        case .application: return s.application
        case .client: return s.client
        case .state: return s.state
        case .wait: return s.waitEvent
        case .sql: return s.query
        case .id: return s.id
        }
    }
}

/// What the user typed, understood. Words are ANDed; a word may be limited to one field (`user:app_orders`), quoted to keep spaces
/// (`"select count"`), or excluded with a minus (`-pg_sleep`, `-user:postgres`). An unknown `word:` is just text.
struct SessionQuery: Equatable, Sendable {
    struct Term: Equatable, Sendable {
        let field: SessionField?
        let text: String
        let excluded: Bool
    }

    let terms: [Term]
    var isEmpty: Bool { terms.isEmpty }

    /// iOS turns a typed " into curly quotes (“ ” „ «»), so all of them quote a phrase.
    private static let quotes: Set<Character> = ["\"", "“", "”", "„", "«", "»"]

    static func parse(_ input: String) -> SessionQuery {
        var terms: [Term] = []
        var i = input.startIndex
        while i < input.endIndex {
            if input[i].isWhitespace { i = input.index(after: i); continue }
            var excluded = false
            if input[i] == "-" {
                let next = input.index(after: i)
                if next < input.endIndex, !input[next].isWhitespace { excluded = true; i = next }
            }
            // an optional "field:" then a word or a quoted phrase
            var field: SessionField?
            if let colon = input[i...].firstIndex(where: { $0 == ":" || $0.isWhitespace || Self.quotes.contains($0) }), input[colon] == ":",
               let known = SessionField.named(String(input[i ..< colon])) {
                field = known
                i = input.index(after: colon)
            }
            var text = ""
            if i < input.endIndex, Self.quotes.contains(input[i]) {
                i = input.index(after: i)
                while i < input.endIndex, !Self.quotes.contains(input[i]) { text.append(input[i]); i = input.index(after: i) }
                if i < input.endIndex { i = input.index(after: i) }   // the closing quote (a missing one just ends the phrase)
            } else {
                while i < input.endIndex, !input[i].isWhitespace { text.append(input[i]); i = input.index(after: i) }
            }
            if !text.isEmpty, !(text == "-" && field == nil) { terms.append(Term(field: field, text: text, excluded: excluded)) }   // a lone "-" is an exclusion still being typed
        }
        return SessionQuery(terms: terms)
    }

    private static func contains(_ haystack: String?, _ needle: String) -> Bool {
        guard let haystack else { return false }
        return haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// The fields a term is found in.
    private func fields(for term: Term, in s: DBSession) -> [SessionField] {
        (term.field.map { [$0] } ?? SessionField.allCases).filter { Self.contains($0.value(of: s), term.text) }
    }

    func matches(_ s: DBSession) -> Bool {
        terms.allSatisfy { term in term.excluded ? fields(for: term, in: s).isEmpty : !fields(for: term, in: s).isEmpty }
    }

    /// Where the words (not the exclusions) were found, in a fixed order, for a hint on the row.
    func matchedFields(in s: DBSession) -> [SessionField] {
        let hit = Set(terms.filter { !$0.excluded }.flatMap { fields(for: $0, in: s) })
        return SessionField.allCases.filter(hit.contains)
    }

    func apply(_ sessions: [DBSession]) -> [DBSession] { isEmpty ? sessions : sessions.filter(matches) }
}

enum SessionSort: String, CaseIterable, Identifiable, Sendable {
    case natural, longest, shortest, user, database, state, blocking, id

    var id: String { rawValue }

    var label: String {
        switch self {
        case .natural: return "Default"
        case .longest: return "Longest first"
        case .shortest: return "Shortest first"
        case .user: return "User"
        case .database: return "Database"
        case .state: return "State"
        case .blocking: return "Blocking others"
        case .id: return "Session id"
        }
    }

    /// Active sessions first, then idle-in-transaction (the risky ones), then the quiet, then anything else.
    private static func stateRank(_ s: DBSession) -> Int {
        let state = (s.state ?? "").lowercased()
        if state == "active" { return 0 }
        if state.hasPrefix("idle in transaction") { return 1 }
        if state == "idle" || state == "inactive" { return 2 }
        return 3
    }

    private static func text(_ a: String?, _ b: String?) -> Bool? {
        switch (a, b) {
        case let (x?, y?):
            let r = x.compare(y, options: [.caseInsensitive, .numeric])
            return r == .orderedSame ? nil : r == .orderedAscending
        case (_?, nil): return true      // a missing value sorts last
        case (nil, _?): return false
        case (nil, nil): return nil
        }
    }

    /// Stable: sessions that compare equal keep the order they came in.
    func sorted(_ sessions: [DBSession]) -> [DBSession] {
        switch self {
        case .natural: return sessions
        case .longest, .shortest:
            let longestFirst = self == .longest
            return stableSorted(sessions) { a, b in
                switch (a.durationSeconds, b.durationSeconds) {
                case let (x?, y?): return x == y ? false : (longestFirst ? x > y : x < y)
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return false
                }
            }
        case .user: return stableSorted(sessions) { Self.text($0.user, $1.user) ?? false }
        case .database: return stableSorted(sessions) { Self.text($0.database, $1.database) ?? false }
        case .id: return stableSorted(sessions) { Self.text($0.id, $1.id) ?? false }
        case .state:
            return stableSorted(sessions) { a, b in
                let (x, y) = (Self.stateRank(a), Self.stateRank(b))
                return x == y ? (a.durationSeconds ?? 0) > (b.durationSeconds ?? 0) : x < y   // inside a state, the longest first
            }
        case .blocking:
            return stableSorted(sessions) { a, b in
                a.blocking.count == b.blocking.count ? (a.durationSeconds ?? 0) > (b.durationSeconds ?? 0) : a.blocking.count > b.blocking.count
            }
        }
    }
}

/// The whole pipeline in one place: state filter, then search, then sort.
enum SessionView {
    static func shown(_ sessions: [DBSession], state: SessionStateFilter, query: SessionQuery, sort: SessionSort) -> [DBSession] {
        sort.sorted(query.apply(SessionFilter.apply(sessions, state)))
    }
}
