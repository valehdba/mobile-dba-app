import XCTest
@testable import MobileDBA

/// F37: reading what an autovacuum worker reports, what is said about the state of autovacuum, and the transaction ID forecast. Pure; the real server is in
/// AutovacuumIntegrationTests.
final class AutovacuumTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func report(enabled: Bool = true, maxWorkers: Int = 3, freeze: Int64 = 200_000_000, workers: [AutovacuumWorker] = [], oldest: [TableXID] = [], behind: [AutovacuumBehind] = []) -> AutovacuumReport {
        var s = AutovacuumSettings(); s.enabled = enabled; s.maxWorkers = maxWorkers; s.freezeMaxAge = freeze
        return AutovacuumReport(settings: s, workers: workers, oldest: oldest, behind: behind, databaseXidAge: oldest.first?.xidAge, now: now)
    }
    private func tbl(_ name: String, age: Int64, toast: Bool = false) -> TableXID { TableXID(schema: "public", table: name, isToast: toast, xidAge: age, multixactAge: 0) }
    private func worker(_ pid: Int, _ table: String, wrap: Bool = false) -> AutovacuumWorker {
        AutovacuumWorker(pid: pid, database: "shop", operation: "VACUUM", table: "public." + table, toPreventWraparound: wrap, runningSeconds: 30)
    }
    private func behind(_ name: String, dead: Int64 = 50_000, threshold: Double = 5_000, last: Date? = nil, off: Bool = false) -> AutovacuumBehind {
        AutovacuumBehind(schema: "public", table: name, deadTuples: dead, liveEstimate: 100_000, threshold: threshold, lastAutovacuum: last, lastVacuum: nil, autovacuumDisabled: off)
    }

    // MARK: what a worker says

    func testTheWorkersQueryTextIsReadIntoItsParts() {
        let a = Autovacuum.parse(query: "autovacuum: VACUUM public.orders")
        XCTAssertEqual(a?.operation, "VACUUM"); XCTAssertEqual(a?.table, "public.orders"); XCTAssertEqual(a?.wraparound, false)
        let b = Autovacuum.parse(query: "autovacuum: VACUUM ANALYZE public.orders")
        XCTAssertEqual(b?.operation, "VACUUM ANALYZE"); XCTAssertEqual(b?.table, "public.orders")
        let c = Autovacuum.parse(query: "autovacuum: VACUUM public.big (to prevent wraparound)")
        XCTAssertEqual(c?.table, "public.big"); XCTAssertEqual(c?.wraparound, true)
        let d = Autovacuum.parse(query: "autovacuum: ANALYZE sales.\"Odd Name\"")
        XCTAssertEqual(d?.operation, "ANALYZE"); XCTAssertEqual(d?.table, "sales.\"Odd Name\"")
        XCTAssertNil(Autovacuum.parse(query: "SELECT 1"), "not an autovacuum worker")
        XCTAssertEqual(Autovacuum.parse(query: "autovacuum: BRIN summarize public.t 1")?.operation, "BRIN summarize public.t 1", "something it does not know is kept whole")
    }

    // MARK: what is said

    func testAHealthyServerHasNothingToSay() {
        XCTAssertTrue(Autovacuum.findings(report(workers: [worker(1, "a")], oldest: [tbl("a", age: 50_000_000)])).isEmpty)
    }

    func testAutovacuumSwitchedOffIsCritical() {
        let f = Autovacuum.findings(report(enabled: false))
        XCTAssertEqual(f.first?.severity, .critical)
        XCTAssertTrue(f[0].text.contains("switched off for the whole server"))
    }

    func testTheOldestTableAgainstTheLimits() {
        let crit = Autovacuum.findings(report(oldest: [tbl("big", age: 1_600_000_000)]))
        XCTAssertEqual(crit.first?.severity, .critical)
        XCTAssertTrue(crit[0].text.contains("big") && crit[0].text.contains("1600 million") && crit[0].text.contains("76 %") && crit[0].text.contains("VACUUM FREEZE"), crit[0].text)
        let running = Autovacuum.findings(report(workers: [worker(7, "big", wrap: true)], oldest: [tbl("big", age: 1_600_000_000)]))
        XCTAssertTrue(running.first { $0.severity == .critical }?.text.contains("An emergency autovacuum is working on it now.") == true)
        let warn = Autovacuum.findings(report(oldest: [tbl("big", age: 1_100_000_000)]))
        XCTAssertEqual(warn.first?.severity, .warning)
        var l = AlertLimits(); l.xidWarnMillions = 500; l.xidCriticalMillions = 900
        XCTAssertEqual(Autovacuum.findings(report(oldest: [tbl("big", age: 1_000_000_000)]), limits: l).first?.severity, .critical, "this database's own limits")
    }

    func testPastTheFreezeAgeWithNobodyWorkingOnItSaysWhy() {
        let f = Autovacuum.findings(report(freeze: 200_000_000, oldest: [tbl("stuck", age: 250_000_000)]))
        XCTAssertTrue(f.contains { $0.text.contains("past autovacuum_freeze_max_age") && $0.text.contains("keeping it from starting") }, f.map(\.text).joined(separator: "\n"))
        let busy = Autovacuum.findings(report(freeze: 200_000_000, workers: [worker(3, "stuck", wrap: true)], oldest: [tbl("stuck", age: 250_000_000)]))
        XCTAssertFalse(busy.contains { $0.text.contains("keeping it from starting") }, "an emergency worker is on it")
        XCTAssertTrue(busy.contains { $0.text.contains("running to prevent wraparound") })
    }

    func testTableThatAreBehindAndWorkersAllBusy() {
        let f = Autovacuum.findings(report(maxWorkers: 2, workers: [worker(1, "a"), worker(2, "b")], behind: [behind("orders", dead: 90_000, threshold: 5_000, last: now.addingTimeInterval(-9 * 86_400))]))
        XCTAssertTrue(f.contains { $0.text.contains("All 2 autovacuum workers are busy") })
        let line = f.first { $0.text.hasPrefix("public.orders") }?.text ?? ""
        XCTAssertTrue(line.contains("18.0 times the point where autovacuum starts") && line.contains("last autovacuum 9d"), line)
        let off = Autovacuum.findings(report(behind: [behind("frozen_off", off: true)])).first?.text ?? ""
        XCTAssertTrue(off.contains("autovacuum is switched off for this table"), off)
        let never = Autovacuum.findings(report(behind: [behind("fresh")])).first?.text ?? ""
        XCTAssertTrue(never.contains("never autovacuumed"), never)
        XCTAssertEqual(behind("x", dead: 10_000, threshold: 5_000).ratio, 2.0, accuracy: 0.0001)
    }

    func testATableBeingVacuumedNowIsNotBehindAndSmallAgesAreNotZeroMillion() {
        let list = [behind("being_worked_on"), behind("waiting")]
        let kept = Autovacuum.excludingWorkedOn(list, workers: [worker(1, "being_worked_on")])
        XCTAssertEqual(kept.map(\.table), ["waiting"])
        XCTAssertEqual(XIDForecast.age(1_600_000_000), "1600 million")
        XCTAssertEqual(XIDForecast.age(150_000), (150_000).formatted())
        XCTAssertEqual(XIDForecast.ageShort(45_000_000), "45 M")
        XCTAssertEqual(XIDForecast.ageShort(999), (999).formatted())
    }

    func testATableShowsItsToastTableUnderItsOwnName() {
        XCTAssertEqual(tbl("orders", age: 1, toast: true).display, "public.orders (toast)")
        XCTAssertEqual(tbl("orders", age: 1).display, "public.orders")
        XCTAssertNotEqual(tbl("orders", age: 1, toast: true).id, tbl("orders", age: 1).id)
    }

    // MARK: the transaction ID forecast

    private func points(days: Double, start: Int64, perDay: Double) -> [SizePoint] {
        var out: [SizePoint] = []
        var t = now.addingTimeInterval(-days * 86_400); let t0 = t
        while t <= now { out.append(SizePoint(time: t, bytes: start + Int64(perDay * t.timeIntervalSince(t0) / 86_400))); t = t.addingTimeInterval(1800) }
        return out
    }
    private func forecast(_ pts: [SizePoint]) -> SpaceForecast {
        SpaceForecast.estimate(pts, capacityBytes: XIDForecast.wraparoundLimit, now: now, flat: XIDForecast.flatPerDay, suddenMin: XIDForecast.suddenMin)
    }

    func testThePaceAndTheDaysToWraparound() throws {
        let f = forecast(points(days: 4, start: 400_000_000, perDay: 20_000_000))      // 480 million now, 20 million a day
        XCTAssertEqual(f.state, .growing)
        XCTAssertEqual(f.perDay / 1_000_000, 20, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(f.daysLeft), (2_100_000_000 - 480_000_000) / 20_000_000, accuracy: 2)
        let s = try XCTUnwrap(XIDForecast.sentence(f))
        XCTAssertTrue(s.hasPrefix("Uses about 20 million transaction IDs a day") && s.contains("2,100 million wraparound limit"), s)
        XCTAssertTrue(XIDForecast.issues(f, limits: .standard).isEmpty, "81 days is far")
    }

    func testAFastPaceWarnsThenIsCriticalAgainstTheDatabasesLimits() {
        let fast = forecast(points(days: 4, start: 1_500_000_000, perDay: 60_000_000))      // 1,740 million now, 60 million a day: 6 days
        let warn = XIDForecast.issues(fast, limits: .standard)
        XCTAssertEqual(warn.first?.severity, .warning)
        XCTAssertTrue(warn[0].text.contains("stops accepting writes"), warn[0].text)
        let faster = forecast(points(days: 4, start: 1_700_000_000, perDay: 90_000_000))     // 2,060 million now: about 0 days
        XCTAssertEqual(XIDForecast.issues(faster, limits: .standard).first?.severity, .critical)
        var relaxed = AlertLimits(); relaxed.forecastWarnDays = 3; relaxed.forecastCriticalDays = 1
        XCTAssertTrue(XIDForecast.issues(fast, limits: relaxed).isEmpty, "6 days is not under a 3-day limit")
    }

    func testAVacuumThatFreezesIsNotAGrowthRateAndTheMeasurementStartsAgain() {
        var pts = points(days: 4, start: 1_000_000_000, perDay: 30_000_000)
        let cut = pts.count / 2
        for i in cut ..< pts.count { pts[i].bytes -= 800_000_000 }                           // a freeze lowered the age by 800 million
        let f = forecast(pts)
        XCTAssertEqual(f.state, .growing)
        XCTAssertEqual(f.perDay / 1_000_000, 30, accuracy: 3, "only the time after the freeze is measured")
        XCTAssertEqual(f.spanDays, 2, accuracy: 0.1)
    }

    func testTooLittleDataAndAFlatAge() {
        XCTAssertNil(XIDForecast.sentence(forecast([])))
        XCTAssertEqual(XIDForecast.sentence(forecast(points(days: 3, start: 100_000_000, perDay: 0))), "The transaction ID age is not growing.")
        XCTAssertTrue(XIDForecast.issues(forecast([]), limits: .standard).isEmpty)
    }

    // MARK: the history

    @MainActor func testTheAgeIsKeptApartFromTheOtherSeriesAndThePhoneRestartsKeepIt() async throws {
        let suite = "xid-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.json")
        let store = HistoryStore(url: url, defaults: d)
        let id = UUID()
        let start = Date().addingTimeInterval(-4 * 86_400)
        for k in 0 ... 192 {
            var s = MetricSample(time: start.addingTimeInterval(Double(k) * 1800)); s.xidAge = 1_500_000_000 + Int64(Double(k) / 48 * 60_000_000); store.record(s, for: id)
        }
        XCTAssertGreaterThan(store.xidPoints(id).count, 100)
        XCTAssertTrue(store.sizePoints(id).isEmpty, "a sample with only an age feeds only the age series")
        try await Task.sleep(nanoseconds: 400_000_000)
        let again = HistoryStore(url: url, defaults: d)
        XCTAssertEqual(again.xidPoints(id).count, store.xidPoints(id).count)
        XCTAssertEqual(try dir.appendingPathComponent("history-xid.json").resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // the dot: 1,740 million and 60 million a day is about 6 days from the limit
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"
        let healthy = DatabaseStatus(kind: .checked, issues: [], checkedAt: Date())
        let withDb = HistoryStore(url: dir.appendingPathComponent("other.json"), defaults: d)
        for k in 0 ... 192 {
            var s = MetricSample(time: start.addingTimeInterval(Double(k) * 1800)); s.xidAge = 1_500_000_000 + Int64(Double(k) / 48 * 60_000_000); withDb.record(s, for: db.id)
        }
        let status = withDb.withForecast(healthy, for: db)
        XCTAssertEqual(status.level, .warning); XCTAssertTrue(status.summary.contains("wraparound limit"), status.summary)
        withDb.remove(db.id)
        XCTAssertTrue(withDb.xidPoints(db.id).isEmpty)
    }

    func testOldSamplesWithoutAnAgeStillLoad() throws {
        XCTAssertNil(try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":1800000000,"c":3}"#.utf8)).xidAge)
        XCTAssertEqual(try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":1800000000,"x":123}"#.utf8)).xidAge, 123)
    }
}
