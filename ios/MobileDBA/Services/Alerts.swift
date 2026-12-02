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
        var unreachableAlerted = false   // this outage has been alerted (F29: it may be reached the check after it began, when quiet hours end)

        init() {}
        private enum CodingKeys: String, CodingKey { case critical, unreachableRuns, unreachableAlerted }
        init(from decoder: Decoder) throws {          // memory written before F29 has no "unreachableAlerted"
            let c = try decoder.container(keyedBy: CodingKeys.self)
            critical = try c.decodeIfPresent(Bool.self, forKey: .critical) ?? false
            unreachableRuns = try c.decodeIfPresent(Int.self, forKey: .unreachableRuns) ?? 0
            unreachableAlerted = try c.decodeIfPresent(Bool.self, forKey: .unreachableAlerted) ?? (unreachableRuns >= AlertRules.unreachableRunsNeeded)
        }
    }
    var entries: [String: Entry] = [:]
}

struct DatabaseAlert: Equatable {
    enum Kind: String, Equatable, CaseIterable { case critical, unreachable }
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
    /// - `quiet` (F29, quiet hours): nothing is sent, and nothing is marked as sent either, so a database that is still critical (or still down) when
    ///   the quiet hours end is alerted at the first check after that. `held` are the alerts that would have been sent.
    /// - `snoozed` (F39): databases the user silenced for a while: held exactly like quiet hours, per database.
    static func evaluate(_ checks: [Check], memory: AlertMemory, known: Set<UUID>, onUnreachable: Bool, quiet: Bool = false, snoozed: Set<UUID> = [])
        -> (alerts: [DatabaseAlert], memory: AlertMemory, held: [DatabaseAlert]) {
        var held: [DatabaseAlert] = []
        var next = AlertMemory()
        for (key, entry) in memory.entries where UUID(uuidString: key).map(known.contains) == true { next.entries[key] = entry }
        var alerts: [DatabaseAlert] = []
        for c in checks {
            let key = c.id.uuidString
            let quiet = quiet || snoozed.contains(c.id)
            var e = next.entries[key] ?? AlertMemory.Entry()
            switch c.level {
            case .critical:
                e.unreachableRuns = 0
                e.unreachableAlerted = false
                if !e.critical {
                    let a = DatabaseAlert(id: c.id, name: c.name, kind: .critical)
                    if quiet { held.append(a) } else { alerts.append(a); e.critical = true }
                }
            case .unreachable:
                e.unreachableRuns += 1       // a critical period is not over just because the database cannot be reached
                if onUnreachable, e.unreachableRuns >= unreachableRunsNeeded, !e.unreachableAlerted {
                    let a = DatabaseAlert(id: c.id, name: c.name, kind: .unreachable)
                    if quiet { held.append(a) } else { alerts.append(a); e.unreachableAlerted = true }
                }
            case .healthy, .warning, .limited:
                e.critical = false
                e.unreachableRuns = 0
                e.unreachableAlerted = false
            case .checking:
                break
            }
            next.entries[key] = e
        }
        return (alerts, next, held)
    }

    /// The identifiers of the notifications of one database.
    static func identifiers(for id: UUID) -> [String] { DatabaseAlert.Kind.allCases.map { "alert-\(id.uuidString)-\($0.rawValue)" } }

    /// The text of a notification: the database name and the level. Nothing else.
    static func text(_ a: DatabaseAlert) -> (title: String, body: String) {
        switch a.kind {
        case .critical: return (a.name, String(localized: "Critical"))
        case .unreachable: return (a.name, String(localized: "Cannot be reached"))
        }
    }
}

// MARK: - Quiet hours (F29)

/// A daily window in which no alert is sent (night, a meeting). The times are the phone's local clock. A window that crosses midnight is fine
/// (22:00 to 07:00). Equal start and end is an empty window, never "all day": a typo must not silence the alerts for good.
struct QuietHours: Codable, Equatable, Sendable {
    var enabled = false
    var startMinute = 22 * 60          // minutes after midnight
    var endMinute = 7 * 60

    var clamped: QuietHours {
        QuietHours(enabled: enabled, startMinute: min(max(startMinute, 0), 1439), endMinute: min(max(endMinute, 0), 1439))
    }

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let q = clamped
        guard q.enabled, q.startMinute != q.endMinute else { return false }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let now = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return q.startMinute < q.endMinute ? (now >= q.startMinute && now < q.endMinute) : (now >= q.startMinute || now < q.endMinute)
    }

    static func label(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }
}

// MARK: - Snooze (F39)

enum SnoozeChoice: String, CaseIterable, Identifiable, Sendable {
    case oneHour, untilTomorrow
    var id: String { rawValue }
    var label: String { self == .oneHour ? "1 hour" : "Until tomorrow morning" }
    /// The identifiers of the notification's action buttons.
    var actionIdentifier: String { self == .oneHour ? "snooze.1h" : "snooze.tomorrow" }
    init?(actionIdentifier: String) {
        guard let c = SnoozeChoice.allCases.first(where: { $0.actionIdentifier == actionIdentifier }) else { return nil }
        self = c
    }

    /// When the snooze ends. "Until tomorrow morning" is the next 08:00 on the phone's clock (this morning, if it is still night).
    func end(from now: Date, calendar: Calendar = .current, morningHour: Int = 8) -> Date {
        switch self {
        case .oneHour: return now.addingTimeInterval(3600)
        case .untilTomorrow:
            return calendar.nextDate(after: now, matching: DateComponents(hour: morningHour, minute: 0, second: 0), matchingPolicy: .nextTime) ?? now.addingTimeInterval(12 * 3600)
        }
    }
}

/// Databases the user silenced for a while, and until when. An alert for a snoozed database is held, not lost: if it is still critical when the snooze
/// ends, it is sent at the first check after that (the same rule as quiet hours).
struct AlertSnoozes: Codable, Equatable, Sendable {
    var until: [String: TimeInterval] = [:]            // database id -> the end, seconds since 1970

    func active(at now: Date) -> Set<UUID> {
        Set(until.compactMap { k, v in v > now.timeIntervalSince1970 ? UUID(uuidString: k) : nil })
    }
    func end(of id: UUID, at now: Date) -> Date? {
        guard let t = until[id.uuidString], t > now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: t)
    }
    mutating func snooze(_ id: UUID, _ choice: SnoozeChoice, now: Date, calendar: Calendar = .current) {
        until[id.uuidString] = choice.end(from: now, calendar: calendar).timeIntervalSince1970
    }
    mutating func end(_ id: UUID) { until[id.uuidString] = nil }
    /// Forgets what has ended and what belongs to a database that is gone.
    mutating func prune(now: Date, known: Set<UUID>) {
        until = until.filter { k, v in v > now.timeIntervalSince1970 && UUID(uuidString: k).map(known.contains) == true }
    }
}

/// What a tap on a notification's button does.
enum AlertActions {
    static let category = "az.postgresql.mobiledba.alert"

    /// Snoozes the database named in the notification. Returns what was done, or nil for a plain tap or something it does not know.
    @discardableResult
    static func handle(actionIdentifier: String, userInfo: [AnyHashable: Any], now: Date = Date(), defaults: UserDefaults = .standard, calendar: Calendar = .current) -> (UUID, SnoozeChoice)? {
        guard let choice = SnoozeChoice(actionIdentifier: actionIdentifier), let raw = userInfo["db"] as? String, let id = UUID(uuidString: raw) else { return nil }
        var s = AlertPrefs.snoozes(defaults)
        s.snooze(id, choice, now: now, calendar: calendar)
        AlertPrefs.save(s, defaults)
        return (id, choice)
    }
}

// MARK: - Preferences

enum AlertPrefs {
    static let enabledKey = "alertsEnabled"
    static let unreachableKey = "alertsOnUnreachable"
    static let memoryKey = "alertsMemory"
    static let lastRunKey = "alertsLastRun"
    static let lastAlertKey = "alertsLastAlert"
    static let quietKey = "alertsQuietHours"          // F29: a QuietHours, JSON
    static let snoozeKey = "alertsSnoozed"            // F39: AlertSnoozes, JSON

    static func enabled(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: enabledKey) }
    static func onUnreachable(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: unreachableKey) }

    static func quietHours(_ d: UserDefaults = .standard) -> QuietHours {
        guard let data = d.data(forKey: quietKey), let q = try? JSONDecoder().decode(QuietHours.self, from: data) else { return QuietHours() }
        return q
    }
    static func save(_ q: QuietHours, _ d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(q) { d.set(data, forKey: quietKey) }
    }

    static func snoozes(_ d: UserDefaults = .standard) -> AlertSnoozes {
        guard let data = d.data(forKey: snoozeKey), let s = try? JSONDecoder().decode(AlertSnoozes.self, from: data) else { return AlertSnoozes() }
        return s
    }
    static func save(_ s: AlertSnoozes, _ d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(s) { d.set(data, forKey: snoozeKey) }
    }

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
        content.categoryIdentifier = AlertActions.category    // F39: the Snooze buttons
        content.userInfo = ["db": alert.id.uuidString]
        let request = UNNotificationRequest(identifier: "alert-\(alert.id.uuidString)-\(alert.kind.rawValue)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// F39: the buttons under an alert. Called once when the app starts. They do not open the app.
    static func registerCategories() {
        let actions = SnoozeChoice.allCases.map { c in
            UNNotificationAction(identifier: c.actionIdentifier, title: c == .oneHour ? String(localized: "Snooze 1 hour") : String(localized: "Snooze until tomorrow"), options: [])
        }
        UNUserNotificationCenter.current().setNotificationCategories([UNNotificationCategory(identifier: AlertActions.category, actions: actions, intentIdentifiers: [], options: [])])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let (id, _) = AlertActions.handle(actionIdentifier: response.actionIdentifier, userInfo: response.notification.request.content.userInfo) else { return }
        center.removeDeliveredNotifications(withIdentifiers: AlertRules.identifiers(for: id))          // the alert that was just snoozed leaves the lock screen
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
        var held: [DatabaseAlert] = []      // quiet hours: would have been sent, will be at the first check after they end if still true
    }

    /// `respectQuiet`: the background check keeps quiet hours; "Check now" is the user looking, so it does not.
    static func run(settings: Settings, notifier: AlertNotifier, defaults: UserDefaults = .standard, now: Date = Date(), respectQuiet: Bool = true) async -> Result {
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
        let snapshots = QuerySnapshotStore.shared
        let wantSnapshot = Set(due.filter { $0.0.kind == .postgres }.map(\.0.id).filter { snapshots.isDue($0) })          // F44
        await withTaskGroup(of: (UUID, String, DatabaseStatus, MetricSample?, QuerySnapshot?).self) { group in
            for (db, backend) in due {
                let sampling = wantSample.contains(db.id)
                let snapshotting = wantSnapshot.contains(db.id)
                group.addTask {
                    let st = await backend.status()
                    let sample: MetricSample? = (sampling && st.level != .unreachable) ? try? await backend.metricSample() : nil     // F21: the background check feeds the history too
                    let snapshot: QuerySnapshot? = (snapshotting && st.level != .unreachable) ? try? await backend.querySnapshot() : nil
                    return (db.id, db.name, st, sample, snapshot)
                }
            }
            let byId = Dictionary(uniqueKeysWithValues: due.map { ($0.0.id, $0.0) })
            for await (id, name, raw, sample, snapshot) in group {
                if let sample { history.record(sample, for: id) }
                if let snapshot { snapshots.record(snapshot, for: id) }
                let st = byId[id].map { history.withForecast(raw, for: $0) } ?? raw        // F31: running out of space is a finding like any other
                checks.append(AlertRules.Check(id: id, name: name, level: st.level))
                statuses[id] = st
            }
        }
        WidgetPublisher.publish(databases: settings.databases, statuses: statuses, defaults: defaults)      // F19: the widget gets this check too
        result.checked = checks.count
        let quiet = respectQuiet && AlertPrefs.quietHours(defaults).contains(now)
        var snoozes = AlertPrefs.snoozes(defaults)
        snoozes.prune(now: now, known: Set(settings.databases.map(\.id)))
        AlertPrefs.save(snoozes, defaults)
        let outcome = AlertRules.evaluate(checks, memory: AlertPrefs.memory(defaults), known: Set(settings.databases.map(\.id)),
                                          onUnreachable: AlertPrefs.onUnreachable(defaults), quiet: quiet, snoozed: snoozes.active(at: now))      // a snooze is the user's own word: "Check now" keeps it too
        AlertPrefs.save(outcome.memory, defaults)
        for a in outcome.alerts { await notifier.post(a) }
        result.alerts = outcome.alerts
        result.held = outcome.held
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
