import XCTest
@testable import MobileDBA

/// F29: quiet hours. No alert inside the window, and nothing is lost: what is still true when it ends is alerted at the first check after.
final class QuietHoursTests: XCTestCase {
    private let a = UUID()
    private var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Baku")!; return c }
    private func at(_ h: Int, _ m: Int = 0) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: h, minute: m))! }

    // MARK: the window

    func testAWindowThatCrossesMidnight() {
        let q = QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60)
        XCTAssertTrue(q.contains(at(22, 0), calendar: cal), "the start is inside")
        XCTAssertTrue(q.contains(at(23, 59), calendar: cal))
        XCTAssertTrue(q.contains(at(0, 0), calendar: cal))
        XCTAssertTrue(q.contains(at(6, 59), calendar: cal))
        XCTAssertFalse(q.contains(at(7, 0), calendar: cal), "the end is outside")
        XCTAssertFalse(q.contains(at(12, 0), calendar: cal))
        XCTAssertFalse(q.contains(at(21, 59), calendar: cal))
    }

    func testAWindowInsideOneDay() {
        let q = QuietHours(enabled: true, startMinute: 13 * 60, endMinute: 14 * 60 + 30)
        XCTAssertFalse(q.contains(at(12, 59), calendar: cal))
        XCTAssertTrue(q.contains(at(13, 0), calendar: cal))
        XCTAssertTrue(q.contains(at(14, 29), calendar: cal))
        XCTAssertFalse(q.contains(at(14, 30), calendar: cal))
    }

    func testOffAndEmptyWindowsAreNeverQuiet() {
        XCTAssertFalse(QuietHours(enabled: false, startMinute: 0, endMinute: 1439).contains(at(3), calendar: cal), "off is off")
        XCTAssertFalse(QuietHours(enabled: true, startMinute: 600, endMinute: 600).contains(at(10), calendar: cal),
                       "the same start and end is no window: a slip must not silence the alerts for good")
        XCTAssertFalse(QuietHours().enabled, "off until the user turns it on")
    }

    func testDamagedValuesAreClamped() {
        let q = QuietHours(enabled: true, startMinute: -50, endMinute: 99_999).clamped
        XCTAssertEqual(q.startMinute, 0); XCTAssertEqual(q.endMinute, 1439)
        XCTAssertEqual(QuietHours.label(7 * 60 + 5), "07:05")
    }

    func testPreferencesSurviveASaveAndABrokenValueReadsAsDefault() {
        let suite = "quiet-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AlertPrefs.quietHours(d), QuietHours())
        let q = QuietHours(enabled: true, startMinute: 23 * 60, endMinute: 6 * 60 + 30)
        AlertPrefs.save(q, d)
        XCTAssertEqual(AlertPrefs.quietHours(d), q)
        d.set(Data("not json".utf8), forKey: AlertPrefs.quietKey)
        XCTAssertEqual(AlertPrefs.quietHours(d), QuietHours())
    }

    // MARK: what is held, and not lost

    private func check(_ level: DatabaseStatus.Level, _ memory: AlertMemory, quiet: Bool, unreachable: Bool = true) -> (alerts: [DatabaseAlert], memory: AlertMemory, held: [DatabaseAlert]) {
        AlertRules.evaluate([AlertRules.Check(id: a, name: "A", level: level)], memory: memory, known: [a], onUnreachable: unreachable, quiet: quiet)
    }

    func testACriticalDatabaseIsHeldDuringQuietHoursAndAlertedAfterwards() {
        let night = check(.critical, AlertMemory(), quiet: true)
        XCTAssertTrue(night.alerts.isEmpty, "nothing is sent in quiet hours")
        XCTAssertEqual(night.held.map(\.kind), [.critical])
        XCTAssertFalse(night.memory.entries[a.uuidString]?.critical ?? true, "and it is not marked as sent")
        let stillNight = check(.critical, night.memory, quiet: true)
        XCTAssertTrue(stillNight.alerts.isEmpty)
        let morning = check(.critical, stillNight.memory, quiet: false)
        XCTAssertEqual(morning.alerts.map(\.kind), [.critical], "still critical when the quiet hours end: told now")
        let later = check(.critical, morning.memory, quiet: false)
        XCTAssertTrue(later.alerts.isEmpty, "and only once")
    }

    func testAProblemThatCuredItselfOvernightIsNeverSent() {
        let night = check(.critical, AlertMemory(), quiet: true)
        let morning = check(.healthy, night.memory, quiet: false)
        XCTAssertTrue(morning.alerts.isEmpty, "it was fine again before the window ended")
        XCTAssertTrue(morning.held.isEmpty)
        let nextCritical = check(.critical, morning.memory, quiet: false)
        XCTAssertEqual(nextCritical.alerts.count, 1, "a new problem alerts as usual")
    }

    func testAnAlertAlreadySentBeforeTheWindowIsNotRepeatedInsideOrAfter() {
        let sent = check(.critical, AlertMemory(), quiet: false)
        XCTAssertEqual(sent.alerts.count, 1)
        let night = check(.critical, sent.memory, quiet: true)
        XCTAssertTrue(night.alerts.isEmpty); XCTAssertTrue(night.held.isEmpty, "nothing new to hold")
        XCTAssertTrue(check(.critical, night.memory, quiet: false).alerts.isEmpty)
    }

    func testAnOutageThatBeganInQuietHoursIsAlertedWhenTheyEnd() {
        var m = AlertMemory()
        var r = check(.unreachable, m, quiet: true); m = r.memory
        XCTAssertTrue(r.held.isEmpty, "the first miss is never an alert")
        r = check(.unreachable, m, quiet: true); m = r.memory
        XCTAssertEqual(r.held.map(\.kind), [.unreachable], "the second miss would have alerted")
        XCTAssertTrue(r.alerts.isEmpty)
        r = check(.unreachable, m, quiet: false); m = r.memory
        XCTAssertEqual(r.alerts.map(\.kind), [.unreachable], "the third, after the window: still down, so now")
        r = check(.unreachable, m, quiet: false)
        XCTAssertTrue(r.alerts.isEmpty, "once per outage")
        r = check(.healthy, r.memory, quiet: false); m = r.memory
        r = check(.unreachable, m, quiet: false); m = r.memory
        r = check(.unreachable, m, quiet: false)
        XCTAssertEqual(r.alerts.count, 1, "a new outage alerts again")
    }

    func testMemoryWrittenBeforeF29StillReadsAndDoesNotAlertAgain() throws {
        let old = #"{"entries":{"\#(a.uuidString)":{"critical":true,"unreachableRuns":3}}}"#
        let m = try JSONDecoder().decode(AlertMemory.self, from: Data(old.utf8))
        XCTAssertTrue(m.entries[a.uuidString]!.critical)
        XCTAssertTrue(m.entries[a.uuidString]!.unreachableAlerted, "an outage already past the second miss was alerted under the old rule")
        XCTAssertTrue(check(.unreachable, m, quiet: false).alerts.isEmpty, "no repeat after an update")
    }

    // MARK: the runner

    @MainActor func testTheBackgroundRunnerKeepsQuietHoursAndCheckNowDoesNot() async {
        final class Spy: AlertNotifier { var posted: [DatabaseAlert] = []; func post(_ alert: DatabaseAlert) async { posted.append(alert) } }
        let suite = "quiet-run-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set(true, forKey: AlertPrefs.unreachableKey)
        AlertPrefs.save(QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60), d)
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Down"; db.host = "127.0.0.1"; db.port = 1; db.username = "u"; db.database = "d"
        s.save(db, password: "pw")
        defer { s.delete(db) }
        let spy = Spy()
        for _ in 0 ..< 2 { _ = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: at(23, 30)) }
        XCTAssertTrue(spy.posted.isEmpty, "two misses at 23:30: held")
        var r = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: at(23, 45))
        XCTAssertTrue(spy.posted.isEmpty); XCTAssertEqual(r.held.count, 1)
        r = await AlertRunner.run(settings: s, notifier: spy, defaults: d, now: at(7, 15))
        XCTAssertEqual(spy.posted, [DatabaseAlert(id: db.id, name: "Down", kind: .unreachable)], "the first check after 07:00")
        XCTAssertTrue(r.held.isEmpty)

        // "Check now" is the user looking: quiet hours do not apply
        let d2 = UserDefaults(suiteName: suite + "-2")!
        defer { d2.removePersistentDomain(forName: suite + "-2") }
        d2.set(true, forKey: AlertPrefs.unreachableKey)
        AlertPrefs.save(QuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60), d2)
        let spy2 = Spy()
        for _ in 0 ..< 2 { _ = await AlertRunner.run(settings: s, notifier: spy2, defaults: d2, now: at(23, 30), respectQuiet: false) }
        XCTAssertEqual(spy2.posted.count, 1, "foreground check ignores quiet hours")
    }
}
