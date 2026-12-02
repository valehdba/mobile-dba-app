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
        let history = HistoryStore.shared
        let wantSample = Set(due.map(\.0.id).filter { history.isDue($0) })        // F21: one extra connection at most once a minute per database
        let snapshots = QuerySnapshotStore.shared
        let wantSnapshot = Set(due.filter { $0.0.kind == .postgres }.map(\.0.id).filter { snapshots.isDue($0) })          // F44: one extra read every few hours
        await withTaskGroup(of: (UUID, DatabaseStatus, MetricSample?, QuerySnapshot?).self) { group in
            for (db, backend) in due {
                let sampling = wantSample.contains(db.id)
                let snapshotting = wantSnapshot.contains(db.id)
                group.addTask {
                    let status = await backend.status()
                    var sample: MetricSample?
                    if sampling, status.level != .unreachable { sample = try? await backend.metricSample() }
                    let snapshot: QuerySnapshot? = (snapshotting && status.level != .unreachable) ? try? await backend.querySnapshot() : nil
                    return (db.id, status, sample, snapshot)
                }
            }
            let byId = Dictionary(uniqueKeysWithValues: due.map { ($0.0.id, $0.0) })
            for await (id, status, sample, snapshot) in group {
                if let sample { history.record(sample, for: id) }
                if let snapshot { snapshots.record(snapshot, for: id) }
                statuses[id] = byId[id].map { history.withForecast(status, for: $0) } ?? status         // F31
                refreshing.remove(id)
            }
        }
        WidgetPublisher.publish(databases: settings.databases, statuses: statuses)      // F19
        AlertRunner.remember(statuses, settings: settings)      // F18: what the user just saw is not alerted about later
    }
}
