import XCTest
@testable import MobileDBA

/// F31: growth and the forecast, the size series, the store, and the finding that reaches the status dot. Pure and file-based; no database needed.
final class SpaceForecastTests: XCTestCase {
    private let gib: Int64 = 1_073_741_824
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Readings every 30 minutes for `days`, growing `perDay` bytes a day from `start`, with a little noise.
    private func series(days: Double, start: Int64, perDay: Double, noise: Double = 0, every: TimeInterval = 1800) -> [SizePoint] {
        var out: [SizePoint] = []
        var t = now.addingTimeInterval(-days * 86_400)
        var i = 0
        while t <= now {
            let wobble = noise * sin(Double(i) * 1.7)
            out.append(SizePoint(time: t, bytes: start + Int64(perDay * t.timeIntervalSince(now.addingTimeInterval(-days * 86_400)) / 86_400 + wobble)))
            t = t.addingTimeInterval(every); i += 1
        }
        return out
    }

    // MARK: the pace

    func testSteadyGrowthIsMeasuredAndGivesARange() throws {
        let pts = series(days: 5, start: 20 * gib, perDay: 2 * Double(gib), noise: 0.05 * Double(gib))
        let f = SpaceForecast.estimate(pts, capacityBytes: 100 * gib + 20 * gib, now: now)
        XCTAssertEqual(f.state, .growing)
        XCTAssertEqual(f.perDay / Double(gib), 2.0, accuracy: 0.1)
        XCTAssertLessThan(f.perDayLow, f.perDayHigh)
        let left = try XCTUnwrap(f.daysLeft)
        // 20 GiB at the start, 30 GiB now, 120 GiB set aside: 90 GiB left at 2 GiB a day
        XCTAssertEqual(left, 45, accuracy: 3)
        XCTAssertLessThanOrEqual(try XCTUnwrap(f.daysLeftFast), left)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(f.daysLeftSlow), left)
        XCTAssertEqual(f.spanDays, 5, accuracy: 0.1)
        XCTAssertTrue(f.runOutSentence?.contains("runs out in about 4") == true || f.runOutSentence?.contains("runs out in about 45") == true, f.runOutSentence ?? "nil")
        XCTAssertTrue(f.growthSentence?.hasPrefix("Grows about 2.0 GiB a day") == true, f.growthSentence ?? "nil")
        let exact = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: Double(gib)), capacityBytes: nil, now: now)
        XCTAssertEqual(exact.growthSentence, "Grows about 1.0 GiB a day.", "no range when there is no spread")
    }

    func testNoCapacityMeansGrowthButNoDate() {
        let f = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: Double(gib)), capacityBytes: nil, now: now)
        XCTAssertEqual(f.state, .growing)
        XCTAssertNil(f.daysLeft); XCTAssertNil(f.runOutSentence)
        XCTAssertNotNil(f.growthSentence)
    }

    func testFlatAndShrinkingAreNotGrowing() {
        let flat = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: 0), capacityBytes: 50 * gib, now: now)
        XCTAssertEqual(flat.state, .notGrowing); XCTAssertEqual(flat.growthSentence, "Not growing."); XCTAssertNil(flat.daysLeft)
        let shrink = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: -0.5 * Double(gib)), capacityBytes: 50 * gib, now: now)
        XCTAssertEqual(shrink.state, .notGrowing)
        XCTAssertTrue(shrink.growthSentence?.hasPrefix("Shrinking") == true, shrink.growthSentence ?? "nil")
        let tiny = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: 500_000), capacityBytes: 50 * gib, now: now)
        XCTAssertEqual(tiny.state, .notGrowing, "under 1 MiB a day is not growth worth forecasting")
    }

    func testAlreadyOverTheSpaceSetAside() {
        let f = SpaceForecast.estimate(series(days: 3, start: 10 * gib, perDay: Double(gib)), capacityBytes: 12 * gib, now: now)
        XCTAssertEqual(f.state, .overCapacity)
        XCTAssertEqual(f.runOutSentence, "The databases already use as much as the space you set.")
    }

    // MARK: not enough to say

    func testTooFewReadingsOrTooShortAStretchSaysSoAndWhy() {
        XCTAssertEqual(SpaceForecast.estimate([], capacityBytes: gib, now: now).state, .notEnough("No size has been recorded yet."))
        let few = SpaceForecast.estimate(Array(series(days: 5, start: gib, perDay: 1000).prefix(5)), capacityBytes: nil, now: now)
        guard case let .notEnough(why) = few.state else { return XCTFail("\(few.state)") }
        XCTAssertTrue(why.contains("Only 5 of the 8"), why)
        let short = SpaceForecast.estimate(series(days: 0.15, start: gib, perDay: 1000, every: 600), capacityBytes: nil, now: now)
        guard case let .notEnough(why2) = short.state else { return XCTFail("\(short.state)") }
        XCTAssertTrue(why2.contains("less than 6 hours"), why2)
    }

    // MARK: sudden changes are not growth

    func testAPurgeRestartsTheMeasurementInsteadOfLyingAboutTheTrend() {
        var pts = series(days: 3, start: 100 * gib, perDay: Double(gib))            // 100 to 103 GiB
        let dropAt = pts.count / 2
        for i in dropAt ..< pts.count { pts[i].bytes -= 40 * gib }                   // a purge of 40 GiB in the middle
        let f = SpaceForecast.estimate(pts, capacityBytes: nil, now: now)
        XCTAssertEqual(f.state, .growing)
        XCTAssertEqual(f.perDay / Double(gib), 1.0, accuracy: 0.15, "only the time after the purge is measured")
        XCTAssertEqual(f.spanDays, 1.5, accuracy: 0.1)
    }

    func testABigLoadRightNowSaysTheMeasurementIsStartingAgain() {
        var pts = series(days: 3, start: 10 * gib, perDay: Double(gib) / 4)
        for i in (pts.count - 3) ..< pts.count { pts[i].bytes += 30 * gib }          // a restore three readings ago
        let f = SpaceForecast.estimate(pts, capacityBytes: 100 * gib, now: now)
        guard case let .notEnough(why) = f.state else { return XCTFail("\(f.state)") }
        XCTAssertTrue(why.contains("changed suddenly"), why)
    }

    func testSmallJitterIsNotASuddenChange() {
        let f = SpaceForecast.estimate(series(days: 4, start: 50 * gib, perDay: Double(gib), noise: 0.2 * Double(gib)), capacityBytes: nil, now: now)
        XCTAssertEqual(f.state, .growing)
        XCTAssertEqual(f.spanDays, 4, accuracy: 0.1, "nothing was cut off")
    }

    func testOnlyTheLastTwoWeeksCount() {
        let old = series(days: 40, start: 0, perDay: 10 * Double(gib))                // an old, much faster pace
        var recent = series(days: 10, start: 400 * gib, perDay: Double(gib))
        recent = recent.map { SizePoint(time: $0.time, bytes: $0.bytes) }
        let f = SpaceForecast.estimate(old.filter { $0.time < now.addingTimeInterval(-10 * 86_400) } + recent, capacityBytes: nil, now: now)
        XCTAssertEqual(f.perDay / Double(gib), 1.0, accuracy: 0.2)
    }

    // MARK: the finding for the dot and the alerts

    func testTheFindingFollowsTheDatabasesOwnLimits() {
        let pts = series(days: 4, start: 20 * gib, perDay: Double(gib))               // 24 GiB now
        var l = AlertLimits(); l.spaceGiB = 34                                        // 10 GiB left at 1 GiB a day: about 10 days
        let f = SpaceForecast.estimate(pts, capacityBytes: Int64(l.spaceGiB) * gib, now: now)
        var issues = SpaceForecast.issues(f, limits: l)
        XCTAssertEqual(issues.first?.severity, .warning, "10 days is under the 14-day limit")
        XCTAssertTrue(issues[0].text.contains("runs out in about 9 days") || issues[0].text.contains("runs out in about 10 days"), issues[0].text)
        l.forecastWarnDays = 7; l.forecastCriticalDays = 3
        XCTAssertTrue(SpaceForecast.issues(f, limits: l).isEmpty, "10 days is not under a 7-day limit")
        l.spaceGiB = 26                                                               // 2 GiB left: about 2 days
        issues = SpaceForecast.issues(SpaceForecast.estimate(pts, capacityBytes: Int64(l.spaceGiB) * gib, now: now), limits: l)
        XCTAssertEqual(issues.first?.severity, .critical)
        l.spaceGiB = 0
        XCTAssertTrue(SpaceForecast.issues(f, limits: l).isEmpty, "no space set: no forecast")
        l.spaceGiB = 20
        let over = SpaceForecast.issues(SpaceForecast.estimate(pts, capacityBytes: 20 * gib, now: now), limits: l)
        XCTAssertEqual(over.first?.severity, .critical)
    }

    func testTheLimitsStayInOrderAndOldFilesLoad() throws {
        var l = AlertLimits(); l.forecastWarnDays = 5; l.forecastCriticalDays = 30; l.spaceGiB = -4
        let c = l.clamped
        XCTAssertEqual(c.forecastCriticalDays, 5, "sooner is worse: critical is never later than warning")
        XCTAssertEqual(c.spaceGiB, 0)
        let old = try JSONDecoder().decode(AlertLimits.self, from: Data(#"{"connectionsWarn":70}"#.utf8))
        XCTAssertEqual(old.spaceGiB, 0); XCTAssertEqual(old.forecastWarnDays, 14); XCTAssertEqual(old.forecastCriticalDays, 3)
    }

    // MARK: the series

    func testTheSeriesKeepsHalfHourlyPointsForSixtyDays() {
        var list: [SizePoint] = []
        let t0 = now
        list = SizeSeries.appending(SizePoint(time: t0, bytes: 5), to: list)
        list = SizeSeries.appending(SizePoint(time: t0.addingTimeInterval(600), bytes: 6), to: list)
        XCTAssertEqual(list.count, 1, "too close to the last one")
        list = SizeSeries.appending(SizePoint(time: t0.addingTimeInterval(1800), bytes: 7), to: list)
        XCTAssertEqual(list.count, 2)
        list = SizeSeries.appending(SizePoint(time: t0.addingTimeInterval(61 * 86_400), bytes: 8), to: list)
        XCTAssertEqual(list.map(\.bytes), [8], "older than 60 days is forgotten")
        XCTAssertEqual(SizeSeries.appending(SizePoint(time: t0, bytes: -1), to: [], minSpacing: 0).count, 0, "a negative size is not a size")
        var many: [SizePoint] = []
        for i in 0 ..< 3000 { many = SizeSeries.appending(SizePoint(time: t0.addingTimeInterval(Double(i) * 1800), bytes: Int64(i)), to: many) }
        XCTAssertLessThanOrEqual(many.count, SizeSeries.maxPoints)
        XCTAssertEqual(many.last?.bytes, 2999)
    }

    func testOldSamplesAndPointsStillDecode() throws {
        let s = try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":1800000000,"c":3}"#.utf8))
        XCTAssertEqual(s.connections, 3); XCTAssertNil(s.sizeBytes)
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        let p = try d.decode(SizePoint.self, from: Data(#"{"t":1800000000,"b":42}"#.utf8))
        XCTAssertTrue(p.wholeServer)
    }

    // MARK: the store

    @MainActor private func tempStore(_ d: UserDefaults) -> (HistoryStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("space-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("history.json")
        return (HistoryStore(url: url, defaults: d), url)
    }

    @MainActor func testSizesAreKeptSeparatelyFromTheDayChartsAndSurviveARestart() async throws {
        let suite = "space-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let (store, url) = tempStore(d)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = UUID()
        for (i, p) in series(days: 3, start: 5 * gib, perDay: Double(gib)).enumerated() {
            var s = MetricSample(time: p.time); s.sizeBytes = p.bytes; s.sizeWholeServer = i % 2 == 0
            store.record(s, for: id)
        }
        XCTAssertGreaterThan(store.sizePoints(id).count, 100, "about 3 days at half an hour")
        XCTAssertLessThan(store.samples(id).count, 1_500, "the day charts keep their own window")
        try await Task.sleep(nanoseconds: 400_000_000)                                    // the writer is asynchronous
        let again = HistoryStore(url: url, defaults: d)
        XCTAssertEqual(again.sizePoints(id).count, store.sizePoints(id).count)
        let sizeFile = url.deletingLastPathComponent().appendingPathComponent("history-size.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sizeFile.path))
        XCTAssertEqual(try sizeFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "not in backups")
        XCTAssertGreaterThan(store.fileBytes, 0)
        store.remove(id)
        XCTAssertTrue(store.sizePoints(id).isEmpty, "forgetting a database forgets its sizes")
    }

    @MainActor func testADamagedSizeFileIsAFreshStartAndOffMeansNothingIsKept() async throws {
        let suite = "space-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let (store, url) = tempStore(d)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("not json".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("history-size.json"))
        XCTAssertTrue(HistoryStore(url: url, defaults: d).sizePoints(UUID()).isEmpty)
        d.set(false, forKey: HistoryStore.enabledKey)
        var s = MetricSample(time: now); s.sizeBytes = gib
        let id = UUID()
        store.record(s, for: id)
        XCTAssertTrue(store.sizePoints(id).isEmpty, "history is switched off")
    }

    @MainActor func testTheDotTurnsOrangeThenRedAsTheSpaceRunsOut() async throws {
        let suite = "space-\(UUID().uuidString)"; let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let (store, url) = tempStore(d)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var db = DirectDatabase(); db.name = "x"; db.host = "h"; db.database = "d"; db.username = "u"
        let start = Date().addingTimeInterval(-4 * 86_400)
        for k in 0 ... 192 {                                                           // 4 days, one reading every half hour, 1 GiB a day
            var s = MetricSample(time: start.addingTimeInterval(Double(k) * 1800)); s.sizeBytes = 20 * gib + Int64(Double(k) / 48 * Double(gib)); store.record(s, for: db.id)
        }
        let healthy = DatabaseStatus(kind: .checked, issues: [], checkedAt: Date())
        XCTAssertEqual(store.withForecast(healthy, for: db).level, .healthy, "no space set: no finding")
        db.limits.spaceGiB = 34                                                        // about 10 GiB left
        let warned = store.withForecast(healthy, for: db)
        XCTAssertEqual(warned.level, .warning); XCTAssertTrue(warned.summary.contains("runs out in about"), warned.summary)
        db.limits.spaceGiB = 26                                                        // about 2 GiB left
        XCTAssertEqual(store.withForecast(healthy, for: db).level, .critical)
        let down = DatabaseStatus.from(error: BackendError.invalid("x"))
        XCTAssertEqual(store.withForecast(down, for: db), down, "an unreachable database stays unreachable")
        var oracle = db; oracle.kind = .oracle
        XCTAssertEqual(store.withForecast(healthy, for: oracle), healthy, "PostgreSQL only")
    }
}
