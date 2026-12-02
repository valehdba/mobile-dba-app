import XCTest
import UserNotifications
@testable import MobileDBA

/// F39: snoozing a database from the notification (or from Settings): when it ends, that it is held and not lost, and what a tap on the button does.
final class SnoozeTests: XCTestCase {
    private var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Baku")!; return c }
    private func at(_ day: Int, _ h: Int, _ m: Int = 0) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m))! }
    private let a = UUID(), b = UUID()

    // MARK: when it ends

    func testOneHourIsOneHour() { XCTAssertEqual(SnoozeChoice.oneHour.end(from: at(2, 14, 30), calendar: cal), at(2, 15, 30)) }

    func testUntilTomorrowMorningIsTheNextEightOClock() {
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(2, 23, 10), calendar: cal), at(3, 8), "late evening: tomorrow 08:00")
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(2, 14, 0), calendar: cal), at(3, 8), "afternoon: tomorrow 08:00")
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(2, 3, 0), calendar: cal), at(2, 8), "still night: this morning")
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(2, 7, 59), calendar: cal), at(2, 8))
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(2, 8, 0), calendar: cal), at(3, 8), "exactly 08:00 is already morning")
        XCTAssertEqual(SnoozeChoice.untilTomorrow.end(from: at(31, 22, 0), calendar: cal), cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 8))!, "across a year end")
    }

    func testTheButtonsAreTheTwoChoices() {
        XCTAssertEqual(SnoozeChoice(actionIdentifier: "snooze.1h"), .oneHour)
        XCTAssertEqual(SnoozeChoice(actionIdentifier: "snooze.tomorrow"), .untilTomorrow)
        XCTAssertNil(SnoozeChoice(actionIdentifier: UNNotificationDefaultActionIdentifier), "a plain tap is not a snooze")
        XCTAssertNil(SnoozeChoice(actionIdentifier: "snooze.forever"))
        XCTAssertEqual(Set(SnoozeChoice.allCases.map(\.actionIdentifier)).count, 2)
    }

    // MARK: the list

    func testSnoozingAndEndingAndWhatHasLapsed() {
        var s = AlertSnoozes()
        let now = at(2, 14)
        s.snooze(a, .oneHour, now: now, calendar: cal)
        s.snooze(b, .untilTomorrow, now: now, calendar: cal)
        XCTAssertEqual(s.active(at: now), [a, b])
        XCTAssertEqual(s.end(of: a, at: now), at(2, 15))
        XCTAssertEqual(s.active(at: at(2, 15, 1)), [b], "a lapsed snooze is over")
        XCTAssertNil(s.end(of: a, at: at(2, 15, 1)))
        s.end(b)
        XCTAssertTrue(s.active(at: now).contains(a) && !s.active(at: now).contains(b), "ended by hand")
        s.snooze(a, .oneHour, now: now, calendar: cal); s.snooze(a, .untilTomorrow, now: now, calendar: cal)
        XCTAssertEqual(s.end(of: a, at: now), at(3, 8), "snoozing again replaces the end")
    }

    func testForgettingWhatHasEndedAndDatabasesThatAreGone() {
        var s = AlertSnoozes()
        let now = at(2, 14); let gone = UUID()
        s.snooze(a, .oneHour, now: now, calendar: cal); s.snooze(b, .oneHour, now: now, calendar: cal); s.snooze(gone, .untilTomorrow, now: now, calendar: cal)
        s.prune(now: at(2, 15, 30), known: [a, b, gone])
        XCTAssertTrue(s.until.keys.contains(gone.uuidString) && !s.until.keys.contains(a.uuidString), "the one-hour snoozes have ended")
        s.prune(now: at(2, 15, 30), known: [a, b])
        XCTAssertTrue(s.until.isEmpty, "a database that was deleted is forgotten")
    }

    func testThePreferenceSurvivesASaveAndABrokenValueReadsAsNothingSnoozed() {
        let suite = "snooze-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AlertPrefs.snoozes(d), AlertSnoozes())
        var s = AlertSnoozes(); s.snooze(a, .oneHour, now: at(2, 14), calendar: cal)
        AlertPrefs.save(s, d)
        XCTAssertEqual(AlertPrefs.snoozes(d), s)
        d.set(Data("nope".utf8), forKey: AlertPrefs.snoozeKey)
        XCTAssertEqual(AlertPrefs.snoozes(d), AlertSnoozes())
    }

    // MARK: the button

    func testATapOnASnoozeButtonSnoozesThatDatabase() {
        let suite = "snooze-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let now = at(2, 22)
        let done = AlertActions.handle(actionIdentifier: "snooze.1h", userInfo: ["db": a.uuidString], now: now, defaults: d, calendar: cal)
        XCTAssertEqual(done?.0, a); XCTAssertEqual(done?.1, .oneHour)
        XCTAssertEqual(AlertPrefs.snoozes(d).end(of: a, at: now), at(2, 23))
        XCTAssertNil(AlertPrefs.snoozes(d).end(of: b, at: now), "only that database")
        AlertActions.handle(actionIdentifier: "snooze.tomorrow", userInfo: ["db": b.uuidString], now: now, defaults: d, calendar: cal)
        XCTAssertEqual(AlertPrefs.snoozes(d).end(of: b, at: now), at(3, 8))
    }

    func testAnythingElseIsIgnored() {
        let suite = "snooze-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertNil(AlertActions.handle(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: ["db": a.uuidString], defaults: d), "a plain tap")
        XCTAssertNil(AlertActions.handle(actionIdentifier: "snooze.1h", userInfo: [:], defaults: d), "no database in the notification")
        XCTAssertNil(AlertActions.handle(actionIdentifier: "snooze.1h", userInfo: ["db": "not-a-uuid"], defaults: d))
        XCTAssertNil(AlertActions.handle(actionIdentifier: "snooze.1h", userInfo: ["db": 42], defaults: d))
        XCTAssertEqual(AlertPrefs.snoozes(d), AlertSnoozes(), "nothing was snoozed")
    }

    @MainActor func testTheButtonsAreRegisteredWithIOSAndTheIdentifiersMatchWhatIsPosted() async {
        SystemNotifier.registerCategories()
        let cats = await UNUserNotificationCenter.current().notificationCategories()
        let c = cats.first { $0.identifier == AlertActions.category }
        XCTAssertEqual(c?.actions.map(\.identifier).sorted(), ["snooze.1h", "snooze.tomorrow"])
        XCTAssertTrue(c?.actions.allSatisfy { !$0.options.contains(.foreground) } == true, "the buttons do not open the app")
        XCTAssertEqual(AlertRules.identifiers(for: a).sorted(), ["alert-\(a.uuidString)-critical", "alert-\(a.uuidString)-unreachable"])
    }

    // MARK: held, not lost

    private func check(_ level: DatabaseStatus.Level, _ id: UUID, _ m: AlertMemory, snoozed: Set<UUID>, unreachable: Bool = true) -> (alerts: [DatabaseAlert], memory: AlertMemory, held: [DatabaseAlert]) {
        AlertRules.evaluate([AlertRules.Check(id: id, name: "X", level: level)], memory: m, known: [a, b], onUnreachable: unreachable, snoozed: snoozed)
    }

    func testASnoozedCriticalDatabaseIsHeldAndAlertedWhenTheSnoozeEnds() {
        let during = check(.critical, a, AlertMemory(), snoozed: [a])
        XCTAssertTrue(during.alerts.isEmpty); XCTAssertEqual(during.held.map(\.kind), [.critical])
        XCTAssertFalse(during.memory.entries[a.uuidString]?.critical ?? true, "not marked as sent")
        let after = check(.critical, a, during.memory, snoozed: [])
        XCTAssertEqual(after.alerts.map(\.kind), [.critical], "still critical when the snooze ends: told now")
        XCTAssertTrue(check(.critical, a, after.memory, snoozed: []).alerts.isEmpty, "and once")
    }

    func testACureDuringTheSnoozeIsNeverSentAndOtherDatabasesAreNotSilenced() {
        let during = check(.critical, a, AlertMemory(), snoozed: [a])
        XCTAssertTrue(check(.healthy, a, during.memory, snoozed: []).alerts.isEmpty, "it was fine again before the snooze ended")
        XCTAssertEqual(check(.critical, b, AlertMemory(), snoozed: [a]).alerts.map(\.kind), [.critical], "b was not snoozed")
    }

    func testAnOutageThatBeganDuringTheSnoozeIsAlertedAfterIt() {
        var m = AlertMemory()
        var r = check(.unreachable, a, m, snoozed: [a]); m = r.memory
        r = check(.unreachable, a, m, snoozed: [a]); m = r.memory
        XCTAssertEqual(r.held.map(\.kind), [.unreachable]); XCTAssertTrue(r.alerts.isEmpty)
        r = check(.unreachable, a, m, snoozed: [])
        XCTAssertEqual(r.alerts.map(\.kind), [.unreachable])
    }

    // MARK: the runner (real checks against a port nothing listens on)

    @MainActor func testTheRunnerKeepsASnoozeEvenForCheckNowAndSendsAfterIt() async {
        final class Spy: AlertNotifier { var posted: [DatabaseAlert] = []; func post(_ alert: DatabaseAlert) async { posted.append(alert) } }
        let suite = "snooze-run-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set(true, forKey: AlertPrefs.unreachableKey)
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Down"; db.host = "127.0.0.1"; db.port = 1; db.username = "u"; db.database = "d"
        s.save(db, password: "pw")
        defer { s.delete(db) }
        let now = at(2, 14)
        var sn = AlertSnoozes(); sn.snooze(db.id, .oneHour, now: now, calendar: cal); AlertPrefs.save(sn, d)
        let spy = Spy()
        for _ in 0 ..< 2 { _ = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: now.addingTimeInterval(60)) }
        XCTAssertTrue(spy.posted.isEmpty, "snoozed: nothing sent")
        let held = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: now.addingTimeInterval(120), respectQuiet: false)
        XCTAssertTrue(spy.posted.isEmpty, "\"Check now\" keeps a snooze too: it is the user's own word"); XCTAssertEqual(held.held.count, 1)
        let after = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: now.addingTimeInterval(3_700))
        XCTAssertEqual(spy.posted, [DatabaseAlert(id: db.id, name: "Down", kind: .unreachable)], "the first check after the snooze")
        XCTAssertTrue(after.held.isEmpty)
        XCTAssertNil(AlertPrefs.snoozes(d).until[db.id.uuidString], "and the lapsed snooze was forgotten")
    }
}
