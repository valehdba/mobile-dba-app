import Foundation
import WidgetKit

/// F19: after every status check, writes the snapshot the widget reads and asks WidgetKit to redraw it.
/// The widget never connects to a database and holds no password: it only shows this file.
enum WidgetPublisher {
    static let showNamesKey = "widgetShowNames"
    static func showNames(_ d: UserDefaults = .standard) -> Bool { d.object(forKey: showNamesKey) as? Bool ?? true }

    static func level(_ l: DatabaseStatus.Level) -> WidgetLevel {
        switch l {
        case .checking: return .checking
        case .healthy: return .healthy
        case .warning: return .warning
        case .critical: return .critical
        case .unreachable: return .unreachable
        case .limited: return .limited
        }
    }

    static func snapshot(databases: [DirectDatabase], statuses: [UUID: DatabaseStatus], showNames: Bool, now: Date = Date()) -> WidgetSnapshot {
        WidgetSnapshot(
            generatedAt: now, showNames: showNames,
            items: databases.map { db in
                WidgetSnapshot.Item(id: db.id.uuidString, name: db.name, group: db.group, level: level((statuses[db.id] ?? DatabaseStatus()).level))
            })
    }

    @MainActor
    static func publish(databases: [DirectDatabase], statuses: [UUID: DatabaseStatus], defaults: UserDefaults = .standard) {
        // nothing checked yet: keep what the widget already shows instead of replacing it with "Checking" everywhere
        let known = statuses.filter { $0.value.kind != .checking }
        guard !known.isEmpty || databases.isEmpty else { return }
        let snap = snapshot(databases: databases, statuses: known, showNames: showNames(defaults))
        if WidgetStore.write(snap) { WidgetCenter.shared.reloadTimelines(ofKind: WidgetStore.kind) }
    }
}
