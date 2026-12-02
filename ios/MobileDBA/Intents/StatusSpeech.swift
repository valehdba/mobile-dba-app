import Foundation

// F24: what Siri and Shortcuts say about the databases. Pure text, no database access. Like the F18 notifications it carries only database
// names and levels: never SQL, a user, a host or any data, because it may be spoken out loud.

enum StatusSpeech {
    struct Item: Equatable {
        let name: String
        let level: WidgetLevel
    }

    static let maxNamed = 5

    static func sentence(_ items: [Item], skipped: Int = 0) -> String {
        var parts: [String] = []
        defer { _ = parts }
        if items.isEmpty && skipped == 0 { return String(localized: "You have no databases saved.") }

        if items.count == 1, let one = items.first {
            parts.append(single(one))
        } else if !items.isEmpty {
            let critical = items.filter { $0.level == .critical || $0.level == .unreachable }
            let warnings = items.filter { $0.level == .warning }
            let limited = items.filter { $0.level == .limited }
            if critical.isEmpty && warnings.isEmpty && limited.isEmpty {
                parts.append(String(localized: "All \(items.count) databases are healthy."))
            } else {
                if !critical.isEmpty { parts.append(String(localized: "\(critical.count) of \(items.count) databases need attention.")) }
                for item in critical.prefix(maxNamed) { parts.append(single(item)) }
                if critical.count > maxNamed { parts.append(String(localized: "And \(critical.count - maxNamed) more.")) }
                if !warnings.isEmpty {
                    parts.append(warnings.count == 1 ? single(warnings[0]) : String(localized: "\(warnings.count) databases have warnings."))
                }
                if !limited.isEmpty { parts.append(String(localized: "\(limited.count) can be reached but not read fully.")) }
                let healthy = items.filter { $0.level == .healthy }.count
                if healthy == 1 { parts.append(String(localized: "1 is healthy.")) }
                else if healthy > 1 { parts.append(String(localized: "\(healthy) are healthy.")) }
            }
        }
        if skipped > 0 { parts.append(String(localized: "\(skipped) could not be checked. Unlock the phone and ask again.")) }
        return parts.joined(separator: " ")
    }

    static func single(_ item: Item) -> String {
        switch item.level {
        case .healthy: return String(localized: "\(item.name) is healthy.")
        case .warning: return String(localized: "\(item.name) has a warning.")
        case .critical: return String(localized: "\(item.name) is critical.")
        case .unreachable: return String(localized: "\(item.name) cannot be reached.")
        case .limited: return String(localized: "\(item.name) can be reached, but this user cannot read everything.")
        case .checking: return String(localized: "\(item.name) is still being checked.")
        }
    }

    static let appLockOn = String(localized: "The app lock is on, so I will not read the status aloud. Open MobileDBA instead.")
}

/// Checks the databases for Shortcuts. The same status check as the home list's dots (`Backend.status()`), read-only.
@MainActor
enum StatusReport {
    struct Result: Equatable {
        var items: [StatusSpeech.Item] = []
        var skipped = 0
        var text: String { StatusSpeech.sentence(items, skipped: skipped) }
    }

    /// - Parameters: `databaseID` one database, `group` one group (case-insensitive); both nil means all.
    static func run(settings: Settings, databaseID: String? = nil, group: String? = nil, appLockOn: Bool = AppLock.isOn()) async -> (text: String, result: Result) {
        if appLockOn { return (StatusSpeech.appLockOn, Result()) }
        let g = group?.trimmingCharacters(in: .whitespaces) ?? ""
        let chosen = settings.databases.filter { db in
            if let databaseID { return db.id.uuidString == databaseID }
            return g.isEmpty || DatabaseGrouping.same(db.group, g)
        }
        var result = Result()
        var due: [(DirectDatabase, Backend)] = []
        for db in chosen {
            guard Keychain.get(db.keychainAccount) != nil else { result.skipped += 1; continue }      // phone not unlocked since it started: not "down"
            due.append((db, settings.backend(for: db.asTarget)))
        }
        var checked: [(String, DatabaseStatus.Level, Int)] = []
        await withTaskGroup(of: (Int, String, DatabaseStatus.Level).self) { group in
            for (i, (db, backend)) in due.enumerated() {
                let name = db.name.isEmpty ? db.host : db.name
                group.addTask { (i, name, await backend.status().level) }
            }
            for await (i, name, level) in group { checked.append((name, level, i)) }
        }
        result.items = checked.sorted { $0.2 < $1.2 }.map { StatusSpeech.Item(name: $0.0, level: WidgetPublisher.level($0.1)) }
        return (result.text, result)
    }
}
