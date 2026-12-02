import Foundation

/// The latest status of every saved database, refreshed in parallel and never more often than `StatusSchedule.minInterval`.
@MainActor
final class StatusStore: ObservableObject {
    @Published private(set) var statuses: [UUID: DatabaseStatus] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    private var lastStarted: [UUID: Date] = [:]
    private var signature: [UUID: Int] = [:]        // what was checked: an edited database (new host, port, user, password) is checked again at once

    func status(for id: UUID) -> DatabaseStatus { statuses[id] ?? DatabaseStatus() }

    func refresh(_ settings: Settings, force: Bool = false) async {
        let now = Date()
        let current = Set(settings.databases.map(\.id))
        for id in statuses.keys where !current.contains(id) { statuses[id] = nil; lastStarted[id] = nil; signature[id] = nil }

        var due: [(DirectDatabase, Backend)] = []
        for db in settings.databases where !refreshing.contains(db.id) {
            let sig = db.hashValue ^ settings.password(for: db).hashValue
            let changed = signature[db.id] != sig
            if changed || StatusSchedule.isDue(last: lastStarted[db.id], now: now, force: force) {
                if changed { statuses[db.id] = DatabaseStatus() }
                signature[db.id] = sig
                lastStarted[db.id] = now
                due.append((db, settings.backend(for: db.asTarget)))
            }
        }
        guard !due.isEmpty else { return }
        refreshing.formUnion(due.map(\.0.id))
        await withTaskGroup(of: (UUID, DatabaseStatus).self) { group in
            for (db, backend) in due { group.addTask { (db.id, await backend.status()) } }
            for await (id, status) in group {
                statuses[id] = status
                refreshing.remove(id)
            }
        }
        WidgetPublisher.publish(databases: settings.databases, statuses: statuses)      // F19
        AlertRunner.remember(statuses, settings: settings)      // F18: what the user just saw is not alerted about later
    }
}
