import XCTest
@testable import MobileDBA

/// F18: when an alert is sent, when it is not, and what it may contain.
final class AlertRulesTests: XCTestCase {
    private let a = UUID(), b = UUID()

    private func run(_ levels: [(UUID, String, DatabaseStatus.Level)], _ memory: AlertMemory = AlertMemory(),
                     known: Set<UUID>? = nil, unreachable: Bool = false) -> (alerts: [DatabaseAlert], memory: AlertMemory, held: [DatabaseAlert]) {
        AlertRules.evaluate(levels.map { AlertRules.Check(id: $0.0, name: $0.1, level: $0.2) }, memory: memory,
                            known: known ?? Set(levels.map { $0.0 }), onUnreachable: unreachable)
    }

    func testTurningCriticalAlertsOnceAndNotAgainWhileItStaysCritical() {
        var r = run([(a, "Orders", .healthy)])
        XCTAssertTrue(r.alerts.isEmpty)
        r = run([(a, "Orders", .critical)], r.memory)
        XCTAssertEqual(r.alerts, [DatabaseAlert(id: a, name: "Orders", kind: .critical)])
        r = run([(a, "Orders", .critical)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty, "still critical: no second notification")
        r = run([(a, "Orders", .critical)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty)
    }

    func testItAlertsAgainAfterTheDatabaseWasOutOfCritical() {
        var r = run([(a, "Orders", .critical)])
        r = run([(a, "Orders", .warning)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty, "a warning is not an alert")
        r = run([(a, "Orders", .critical)], r.memory)
        XCTAssertEqual(r.alerts.count, 1, "critical again after a quieter time is news")
    }

    func testAFirstCheckThatIsAlreadyCriticalAlerts() {
        XCTAssertEqual(run([(a, "Orders", .critical)]).alerts.count, 1)
    }

    func testWarningsHealthyAndLimitedNeverAlert() {
        for level in [DatabaseStatus.Level.healthy, .warning, .limited, .checking] {
            XCTAssertTrue(run([(a, "x", level)]).alerts.isEmpty, "\(level)")
        }
    }

    func testUnreachableIsOffByDefaultAndNeedsTwoChecksInARowWhenOn() {
        var r = run([(a, "Orders", .unreachable)])
        r = run([(a, "Orders", .unreachable)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty, "off by default")

        r = run([(a, "Orders", .unreachable)], unreachable: true)
        XCTAssertTrue(r.alerts.isEmpty, "one miss can be a phone without signal")
        r = run([(a, "Orders", .unreachable)], r.memory, unreachable: true)
        XCTAssertEqual(r.alerts, [DatabaseAlert(id: a, name: "Orders", kind: .unreachable)])
        r = run([(a, "Orders", .unreachable)], r.memory, unreachable: true)
        XCTAssertTrue(r.alerts.isEmpty, "once per outage")
    }

    func testAnUnreachableRunIsBrokenByASuccessfulCheck() {
        var r = run([(a, "Orders", .unreachable)], unreachable: true)
        r = run([(a, "Orders", .healthy)], r.memory, unreachable: true)
        r = run([(a, "Orders", .unreachable)], r.memory, unreachable: true)
        XCTAssertTrue(r.alerts.isEmpty, "two misses that are not in a row")
    }

    func testBeingUnreachableDoesNotEndACriticalPeriod() {
        var r = run([(a, "Orders", .critical)])
        r = run([(a, "Orders", .unreachable)], r.memory)
        r = run([(a, "Orders", .critical)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty, "a lost connection in the middle is not a recovery")
    }

    func testDatabasesAreIndependentAndDeletedOnesAreForgotten() {
        var r = run([(a, "A", .critical), (b, "B", .healthy)])
        XCTAssertEqual(r.alerts.map(\.name), ["A"])
        r = run([(b, "B", .critical)], r.memory, known: [b])        // A was deleted
        XCTAssertEqual(r.alerts.map(\.name), ["B"])
        XCTAssertNil(r.memory.entries[a.uuidString], "memory of a deleted database is dropped")
        // a database that could not be checked this time (e.g. its password was unreadable) keeps what was known
        r = run([(b, "B", .critical)], r.memory, known: [a, b])
        XCTAssertTrue(r.alerts.isEmpty)
    }

    func testANotCheckedDatabaseKeepsItsMemory() {
        var r = run([(a, "A", .critical)])
        r = run([], r.memory, known: [a])
        XCTAssertEqual(r.memory.entries[a.uuidString]?.critical, true)
        r = run([(a, "A", .critical)], r.memory)
        XCTAssertTrue(r.alerts.isEmpty, "no repeat after a skipped round")
    }

    func testTheNotificationCarriesOnlyTheNameAndTheLevel() {
        let t = AlertRules.text(DatabaseAlert(id: a, name: "Orders PG", kind: .critical))
        XCTAssertEqual(t.title, "Orders PG")
        XCTAssertEqual(t.body, "Critical")
        XCTAssertEqual(AlertRules.text(DatabaseAlert(id: a, name: "Orders PG", kind: .unreachable)).body, "Cannot be reached")
    }

    func testMemorySurvivesBeingSaved() {
        let suite = "alert-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AlertPrefs.memory(d), AlertMemory())
        let r = run([(a, "A", .critical)])
        AlertPrefs.save(r.memory, d)
        XCTAssertEqual(AlertPrefs.memory(d), r.memory)
        XCTAssertFalse(AlertPrefs.enabled(d), "off until the user turns it on")
        XCTAssertFalse(AlertPrefs.onUnreachable(d))
    }

    @MainActor func testTheRunnerChecksReachableDatabasesAndSendsTheAlertThroughTheNotifier() async {
        final class Spy: AlertNotifier { var posted: [DatabaseAlert] = []; func post(_ alert: DatabaseAlert) async { posted.append(alert) } }
        let suite = "alert-run-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set(true, forKey: AlertPrefs.unreachableKey)
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Down"; db.host = "127.0.0.1"; db.port = 1; db.username = "u"; db.database = "d"
        s.save(db, password: "pw")
        defer { s.delete(db) }
        let spy = Spy()
        var r = await AlertRunner.run(settings: s, notifier: spy, defaults: d)
        XCTAssertEqual(r.checked, 1); XCTAssertEqual(r.skipped, 0); XCTAssertTrue(spy.posted.isEmpty, "first miss")
        r = await AlertRunner.run(settings: s, notifier: spy, defaults: d)
        XCTAssertEqual(spy.posted, [DatabaseAlert(id: db.id, name: "Down", kind: .unreachable)], "second miss in a row")
        XCTAssertNotNil(d.string(forKey: AlertPrefs.lastAlertKey))
    }

    @MainActor func testADatabaseWhosePasswordCannotBeReadIsSkippedNotReportedDown() async {
        final class Spy: AlertNotifier { var posted: [DatabaseAlert] = []; func post(_ alert: DatabaseAlert) async { posted.append(alert) } }
        let suite = "alert-skip-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set(true, forKey: AlertPrefs.unreachableKey)
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Locked"; db.host = "127.0.0.1"; db.port = 1; db.username = "u"; db.database = "d"
        s.save(db, password: "pw")
        Keychain.delete(db.keychainAccount)        // as if the Keychain would not give it (phone locked since boot)
        defer { s.delete(db) }
        let spy = Spy()
        for _ in 0 ..< 3 { _ = await AlertRunner.run(settings: s, notifier: spy, defaults: d) }
        XCTAssertTrue(spy.posted.isEmpty, "an unreadable password is not an outage")
    }

    @MainActor func testTheKeychainClassFollowsTheAlertsSettingAndKeepsThePassword() {
        let suite = "alert-kc-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "K"; db.host = "h"
        s.save(db, password: "secret-pw")
        defer { s.delete(db) }
        s.applyAlertKeychainClass(enabled: true)
        XCTAssertEqual(s.password(for: db), "secret-pw")
        s.applyAlertKeychainClass(enabled: false)
        XCTAssertEqual(s.password(for: db), "secret-pw")
    }
}
