import Foundation

// F19: what the home-screen widget shows. The app writes this small file after every status check; the widget only reads it.
// It is compiled into both the app and the widget extension. It holds database NAMES, groups and a level, nothing else: no host, user,
// password, SQL or data, and the widget never opens a connection.

enum WidgetLevel: String, Codable, CaseIterable, Sendable {
    case critical, unreachable, warning, limited, checking, healthy

    /// Worst first: what the widget lists first and what decides the colour of a summary.
    var rank: Int {
        switch self {
        case .critical: return 0
        case .unreachable: return 1
        case .warning: return 2
        case .limited: return 3
        case .checking: return 4
        case .healthy: return 5
        }
    }

    var label: String {
        switch self {
        case .critical: return "Critical"
        case .unreachable: return "Unreachable"
        case .warning: return "Warning"
        case .limited: return "Limited"
        case .checking: return "Checking"
        case .healthy: return "Healthy"
        }
    }
}

struct WidgetSnapshot: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var name: String
        var group: String
        var level: WidgetLevel
    }

    var generatedAt: Date
    var showNames: Bool = true            // off: the widget shows "Database 1, 2 ..." so names are not on the home screen
    var items: [Item]

    static let empty = WidgetSnapshot(generatedAt: .distantPast, items: [])

    /// The groups in use, for the widget's "which group" choice.
    var groups: [String] {
        var out: [String] = []
        for i in items where !i.group.isEmpty && !out.contains(where: { $0.compare(i.group, options: .caseInsensitive) == .orderedSame }) { out.append(i.group) }
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The databases of one group (empty or nil = all), worst first and then by name, so a problem is never hidden below the cut.
    func items(inGroup group: String?) -> [Item] {
        let g = group?.trimmingCharacters(in: .whitespaces) ?? ""
        let chosen = g.isEmpty ? items : items.filter { $0.group.compare(g, options: .caseInsensitive) == .orderedSame }
        return chosen.sorted {
            $0.level.rank != $1.level.rank ? $0.level.rank < $1.level.rank : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// How many databases are at each level.
    static func counts(_ items: [Item]) -> [WidgetLevel: Int] {
        Dictionary(items.map { ($0.level, 1) }, uniquingKeysWith: +)
    }

    /// The name to show: the real one, or a neutral one when names are hidden. `index` is the position in the list shown (1 based).
    func displayName(_ item: Item, index: Int) -> String { showNames ? item.name : "Database \(index)" }

    /// The list for a widget with room for `capacity` rows. If there are more databases than rows, the last row says how many more there are
    /// and the worst ones are all in the rows above it.
    static func rows(_ items: [Item], capacity: Int) -> (shown: [Item], hidden: Int) {
        guard capacity > 0 else { return ([], items.count) }
        if items.count <= capacity { return (items, 0) }
        return (Array(items.prefix(capacity - 1)), items.count - (capacity - 1))
    }

}

/// How old the data is. The widget cannot refresh anything itself, so it must show when it was last checked.
enum AgeText: Equatable {
    case never, justNow, minutes(Int), hours(Int), days(Int)

    static func make(_ date: Date, now: Date) -> AgeText {
        guard date != .distantPast else { return .never }
        let s = max(0, now.timeIntervalSince(date))
        if s < 90 { return .justNow }
        if s < 3600 { return .minutes(Int(s / 60)) }
        if s < 86400 { return .hours(Int(s / 3600)) }
        return .days(Int(s / 86400))
    }

    /// For tests and accessibility fallbacks: the English words.
    var english: String {
        switch self {
        case .never: return "not checked yet"
        case .justNow: return "just now"
        case let .minutes(n): return "\(n) min ago"
        case let .hours(n): return "\(n) h ago"
        case let .days(n): return "\(n) d ago"
        }
    }
}

/// The shared file in the App Group container. A missing container (not signed for the group) reads as an empty snapshot and writes nothing.
enum WidgetStore {
    static let appGroup = "group.az.postgresql.mobiledba"
    static let fileName = "widget-status.json"
    static let kind = "MobileDBAStatusWidget"

    static func url(container: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)) -> URL? {
        container?.appendingPathComponent(fileName)
    }

    static func read(from url: URL? = url()) -> WidgetSnapshot {
        guard let url, let data = try? Data(contentsOf: url) else { return .empty }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        return (try? d.decode(WidgetSnapshot.self, from: data)) ?? .empty
    }

    @discardableResult
    static func write(_ snapshot: WidgetSnapshot, to url: URL? = url()) -> Bool {
        guard let url else { return false }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        guard let data = try? e.encode(snapshot) else { return false }
        return (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }
}
