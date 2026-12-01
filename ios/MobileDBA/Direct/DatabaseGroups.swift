import Foundation

// Groups for the saved databases ("Production", "Staging" ...): a group is just a name on a database. The rules for names, ordering, renaming and
// the one-line status of a group are pure and tested here; storage is in Settings, the screens in TargetsView / GroupsView / DatabaseFormView.

struct DatabaseGroup: Identifiable, Equatable {
    let name: String                 // "" is the databases that have no group
    let databases: [DirectDatabase]
    var id: String { name }
    var isUngrouped: Bool { name.isEmpty }
    var title: String { isUngrouped ? "Ungrouped" : name }
}

enum DatabaseGrouping {
    static let maxLength = 40

    /// What was typed, made tidy: trimmed, runs of spaces and line breaks become one space, at most 40 characters.
    static func normalize(_ raw: String) -> String {
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }

    static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }

    /// "production" typed when "Production" already exists is the same group: the existing spelling wins.
    static func canonical(_ raw: String, existing: [String]) -> String {
        let name = normalize(raw)
        return existing.first(where: { same($0, name) }) ?? name
    }

    /// The names in use, in the order they are shown.
    static func names(_ dbs: [DirectDatabase], order: [String]) -> [String] {
        var seen: [String] = []
        for d in dbs where !d.group.isEmpty && !seen.contains(where: { same($0, d.group) }) { seen.append(d.group) }
        var out: [String] = []
        for o in order {
            if let match = seen.first(where: { same($0, o) }), !out.contains(match) { out.append(match) }     // the saved order first
        }
        let rest = seen.filter { name in !out.contains(name) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return out + rest
    }

    /// Groups in display order, each with its databases sorted by name; databases with no group come last.
    static func groups(_ dbs: [DirectDatabase], order: [String]) -> [DatabaseGroup] {
        func sorted(_ list: [DirectDatabase]) -> [DirectDatabase] {
            list.sorted { ($0.name.isEmpty ? $0.host : $0.name).localizedStandardCompare($1.name.isEmpty ? $1.host : $1.name) == .orderedAscending }
        }
        var out = names(dbs, order: order).map { n in DatabaseGroup(name: n, databases: sorted(dbs.filter { same($0.group, n) })) }
        let loose = dbs.filter { $0.group.isEmpty }
        if !loose.isEmpty { out.append(DatabaseGroup(name: "", databases: sorted(loose))) }
        return out
    }

    /// Renames a group. If another group already has the new name (any case), the two become one.
    static func renamed(_ dbs: [DirectDatabase], from old: String, to raw: String) -> [DirectDatabase] {
        let others = Array(Set(dbs.map(\.group).filter { !$0.isEmpty && !same($0, old) }))
        let target = canonical(raw, existing: others)
        return dbs.map { d in
            var copy = d
            if same(d.group, old) { copy.group = target }
            return copy
        }
    }

    /// Deleting a group never deletes databases: they just have no group any more.
    static func deleted(_ dbs: [DirectDatabase], group: String) -> [DirectDatabase] {
        dbs.map { d in
            var copy = d
            if same(d.group, group) { copy.group = "" }
            return copy
        }
    }

    /// The saved order without names no database uses any more, and without duplicates.
    static func pruned(_ order: [String], _ dbs: [DirectDatabase]) -> [String] { names(dbs, order: order).filter { n in order.contains { same($0, n) } } }
}

/// The one line shown on a group's header.
struct GroupStatus: Equatable {
    let level: DatabaseStatus.Level
    let text: String

    static func summarize(_ levels: [DatabaseStatus.Level]) -> GroupStatus {
        func count(_ l: DatabaseStatus.Level) -> Int { levels.filter { $0 == l }.count }
        let critical = count(.critical), unreachable = count(.unreachable), warning = count(.warning), checking = count(.checking)
        var parts: [String] = []
        if critical > 0 { parts.append("\(critical) critical") }
        if unreachable > 0 { parts.append("\(unreachable) unreachable") }
        if warning > 0 { parts.append("\(warning) warning\(warning == 1 ? "" : "s")") }
        let level: DatabaseStatus.Level = critical > 0 ? .critical : (unreachable > 0 ? .unreachable : (warning > 0 ? .warning : .healthy))
        if !parts.isEmpty { return GroupStatus(level: level, text: parts.joined(separator: " · ")) }
        if levels.isEmpty || checking == levels.count { return GroupStatus(level: .checking, text: "Checking…") }
        if checking > 0 { return GroupStatus(level: .checking, text: "\(levels.count - checking) of \(levels.count) checked") }
        return GroupStatus(level: .healthy, text: "All healthy")
    }
}
