import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

// F18: a local notification when a database turns critical, checked when iOS gives the app background time.
//
// This is best effort and says so in the UI: iOS decides when (about every 15 minutes at the soonest, usually much less often, and not at
// all if Background App Refresh is off or the phone is in Low Power Mode). It is not a monitoring system. A notification carries only the
// database name and the level, never SQL, a user name or data.

// MARK: - The rules (pure)

struct AlertMemory: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var critical = false          // already alerted for this critical period: stays quiet until it has been healthy again
        var unreachableRuns = 0       // consecutive checks that could not connect
    }
    var entries: [String: Entry] = [:]
}

struct DatabaseAlert: Equatable {
    enum Kind: String, Equatable { case critical, unreachable }
    let id: UUID
    let name: String
    let kind: Kind
}

enum AlertRules {
    /// Unreachable is only reported after this many checks in a row: a phone in a tunnel or without signal is not a database outage.
    static let unreachableRunsNeeded = 2

    struct Check {
        let id: UUID
        let name: String
        let level: DatabaseStatus.Level
    }

    /// Compares the checks with what was known and returns the alerts to send and the new memory.
    /// - A database that turns critical alerts once, and again only after it has been out of critical.
    /// - An unreachable database alerts (only if `onUnreachable`) on the second check in a row, once per outage.
    /// - `known` are all saved databases: memory of a deleted one is dropped; one that was not checked this time keeps its memory.
    static func evaluate(_ checks: [Check], memory: AlertMemory, known: Set<UUID>, onUnreachable: Bool) -> (alerts: [DatabaseAlert], memory: AlertMemory) {
        var next = AlertMemory()
        for (key, entry) in memory.entries where UUID(uuidString: key).map(known.contains) == true { next.entries[key] = entry }
        var alerts: [DatabaseAlert] = []
        for c in checks {
            let key = c.id.uuidString
            var e = next.entries[key] ?? AlertMemory.Entry()
            switch c.level {
            case .critical:
                e.unreachableRuns = 0
                if !e.critical { alerts.append(DatabaseAlert(id: c.id, name: c.name, kind: .critical)) }
                e.critical = true
            case .unreachable:
                e.unreachableRuns += 1       // a critical period is not over just because the database cannot be reached
                if onUnreachable, e.unreachableRuns == unreachableRunsNeeded { alerts.append(DatabaseAlert(id: c.id, name: c.name, kind: .unreachable)) }
            case .healthy, .warning, .limited:
                e.critical = false
                e.unreachableRuns = 0
            case .checking:
                break
            }
            next.entries[key] = e
        }
        return (alerts, next)
    }

    /// The text of a notification: the database name and the level. Nothing else.
    static func text(_ a: DatabaseAlert) -> (title: String, body: String) {
        switch a.kind {
        case .critical: return (a.name, String(localized: "Critical"))
        case .unreachable: return (a.name, String(localized: "Cannot be reached"))
        }
    }
}

// MARK: - Preferences

enum AlertPrefs {
    static let enabledKey = "alertsEnabled"
    static let unreachableKey = "alertsOnUnreachable"
    static let memoryKey = "alertsMemory"
    static let lastRunKey = "alertsLastRun"
    static let lastAlertKey = "alertsLastAlert"

    static func enabled(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: enabledKey) }
    static func onUnreachable(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: unreachableKey) }

    static func memory(_ d: UserDefaults = .standard) -> AlertMemory {
        guard let data = d.data(forKey: memoryKey), let m = try? JSONDecoder().decode(AlertMemory.self, from: data) else { return AlertMemory() }
        return m
    }
    static func save(_ m: AlertMemory, _ d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(m) { d.set(data, forKey: memoryKey) }
    }
}

// MARK: - Notifications

protocol AlertNotifier {
    func post(_ alert: DatabaseAlert) async
}

final class SystemNotifier: NSObject, AlertNotifier, UNUserNotificationCenterDelegate {
    static let shared = SystemNotifier()

    /// Asks iOS for permission (the system dialog shows once); returns whether alerts may be shown.
    func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func isAllowed() async -> Bool {
        let s = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return s == .authorized || s == .provisional || s == .ephemeral
    }

    func post(_ alert: DatabaseAlert) async {
        let t = AlertRules.text(alert)
        let content = UNMutableNotificationContent()
        content.title = t.title
        content.body = t.body
        content.sound = .default
        content.threadIdentifier = alert.id.uuidString        // alerts of one database stack together
        let request = UNNotificationRequest(identifier: "alert-\(alert.id.uuidString)-\(alert.kind.rawValue)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// While the app is open an alert is still shown as a banner (the user pressed "Check now").
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

// MARK: - One check run (background or "Check now")

@MainActor
enum AlertRunner {
    struct Result: Equatable {
        var checked = 0
        var skipped = 0          // passwords the Keychain would not give (phone not unlocked since it started): not checked, never reported as down
        var alerts: [DatabaseAlert] = []
    }

    static func run(settings: Settings, notifier: AlertNotifier, defaults: UserDefaults = .standard) async -> Result {
        var result = Result()
        var due: [(DirectDatabase, Backend)] = []
        for db in settings.databases {
            guard Keychain.get(db.keychainAccount) != nil else { result.skipped += 1; continue }
            due.append((db, settings.backend(for: db.asTarget)))
        }
        var checks: [AlertRules.Check] = []
        var statuses: [UUID: DatabaseStatus] = [:]
        let history = HistoryStore.shared
        let wantSample = Set(due.map(\.0.id).filter { history.isDue($0) })
        await withTaskGroup(of: (UUID, String, DatabaseStatus, MetricSample?).self) { group in
            for (db, backend) in due {
                let sampling = wantSample.contains(db.id)
                group.addTask {
                    let st = await backend.status()
                    let sample: MetricSample? = (sampling && st.level != .unreachable) ? try? await backend.metricSample() : nil     // F21: the background check feeds the history too
                    return (db.id, db.name, st, sample)
                }
            }
            for await (id, name, st, sample) in group {
                checks.append(AlertRules.Check(id: id, name: name, level: st.level))
                statuses[id] = st
                if let sample { history.record(sample, for: id) }
            }
        }
        WidgetPublisher.publish(databases: settings.databases, statuses: statuses, defaults: defaults)      // F19: the widget gets this check too
        result.checked = checks.count
        let outcome = AlertRules.evaluate(checks, memory: AlertPrefs.memory(defaults), known: Set(settings.databases.map(\.id)),
                                          onUnreachable: AlertPrefs.onUnreachable(defaults))
        AlertPrefs.save(outcome.memory, defaults)
        for a in outcome.alerts { await notifier.post(a) }
        result.alerts = outcome.alerts
        defaults.set(Date().timeIntervalSince1970, forKey: AlertPrefs.lastRunKey)
        if let last = outcome.alerts.last {
            let t = AlertRules.text(last)
            defaults.set("\(t.title): \(t.body)", forKey: AlertPrefs.lastAlertKey)
        }
        return result
    }

    /// Keeps the memory current from what the user already saw on screen, without notifying: an alert for something they are looking at is noise.
    static func remember(_ statuses: [UUID: DatabaseStatus], settings: Settings, defaults: UserDefaults = .standard) {
        guard AlertPrefs.enabled(defaults) else { return }
        let checks = settings.databases.compactMap { db -> AlertRules.Check? in
            statuses[db.id].map { AlertRules.Check(id: db.id, name: db.name, level: $0.level) }
        }
        let outcome = AlertRules.evaluate(checks, memory: AlertPrefs.memory(defaults), known: Set(settings.databases.map(\.id)),
                                          onUnreachable: AlertPrefs.onUnreachable(defaults))
        AlertPrefs.save(outcome.memory, defaults)
    }
}

/// A task may be completed only once: whichever of "done" and "out of time" comes first.
private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
}

// MARK: - Scheduling

enum AlertScheduler {
    static let taskIdentifier = "az.postgresql.mobiledba.alertcheck"
    static let earliest: TimeInterval = 15 * 60

    /// Call once at launch, before the app finishes starting.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            handle(task)
        }
    }

    /// Asks iOS for background time. iOS decides when, if at all.
    static func schedule() {
        guard AlertPrefs.enabled() else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliest)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier) }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()            // the next one first: it must survive this one failing
        let finished = CompletionFlag()
        let work = Task { @MainActor in
            guard AlertPrefs.enabled() else { if finished.first() { task.setTaskCompleted(success: true) }; return }
            _ = await AlertRunner.run(settings: Settings(), notifier: SystemNotifier.shared)
            if finished.first() { task.setTaskCompleted(success: true) }
        }
        task.expirationHandler = {         // iOS wants the time back: stop at once, the next run is already scheduled
            work.cancel()
            if finished.first() { task.setTaskCompleted(success: false) }
        }
    }

    static var backgroundRefreshAvailable: Bool { UIApplication.shared.backgroundRefreshStatus == .available }
}
