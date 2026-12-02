import Foundation

/// F22: saved statements. Only the SQL text and a name: never a result. One file in the app's folder, excluded from backups, at most 50.
struct QuerySnippet: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var sql: String
}

enum QuerySnippetRules {
    static let maxSnippets = 50
    static let maxNameLength = 60

    /// Adds or replaces (same name, ignoring case); the newest first. Returns nil with a reason when it cannot be saved.
    static func saving(name rawName: String, sql: String, into list: [QuerySnippet]) -> (list: [QuerySnippet], problem: String?) {
        let name = String(rawName.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(maxNameLength))
        if name.isEmpty { return (list, "Give the snippet a name.") }
        if sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (list, "There is nothing to save.") }
        if sql.count > QueryCheck.maxLength { return (list, "The query is too long to save.") }
        var out = list.filter { $0.name.compare(name, options: .caseInsensitive) != .orderedSame }
        out.insert(QuerySnippet(name: name, sql: sql), at: 0)
        if out.count > maxSnippets { return (list, "At most \(maxSnippets) snippets. Delete one first.") }
        return (out, nil)
    }
}

@MainActor
final class QuerySnippets: ObservableObject {
    static let shared = QuerySnippets()
    @Published private(set) var items: [QuerySnippet] = []
    private let url: URL?
    private let writer = DispatchQueue(label: "snippets.writer", qos: .utility)      // in order, so the last save is the file

    init(url: URL? = QuerySnippets.defaultURL()) {
        self.url = url
        if let url, let raw = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([QuerySnippet].self, from: raw) { items = list }
    }

    nonisolated static func defaultURL() -> URL? {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appendingPathComponent("query-snippets.json")
    }

    /// Returns the reason it could not be saved, or nil.
    func save(name: String, sql: String) -> String? {
        let r = QuerySnippetRules.saving(name: name, sql: sql, into: items)
        if r.problem == nil { items = r.list; persist() }
        return r.problem
    }

    func delete(_ id: UUID) { items.removeAll { $0.id == id }; persist() }

    private func persist() {
        guard let url, let raw = try? JSONEncoder().encode(items) else { return }
        writer.async {
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}
