import XCTest
@testable import MobileDBA

/// F21: what is kept, what a chart may draw, and when a trend is claimed.
final class HistoryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func s(_ minutes: Double, conns: Int? = 10, max: Int? = 100, waiting: Int? = 0, hits: Int64? = nil, reads: Int64? = nil) -> MetricSample {
        MetricSample(time: t0.addingTimeInterval(minutes * 60), connections: conns, maxConnections: max, waiting: waiting, cacheHits: hits, cacheReads: reads)
    }

    // MARK: keeping

    func testASampleTooCloseToTheLastOneIsNotKept() {
        var l = History.appending(s(0), to: [])
        l = History.appending(s(0.5), to: l)            // 30 s later
        XCTAssertEqual(l.count, 1)
        l = History.appending(s(1), to: l)
        XCTAssertEqual(l.count, 2)
    }

    func testOnlyTheLastDayIsKept() {
        var l: [MetricSample] = []
        for m in stride(from: 0.0, through: 30 * 60, by: 5) { l = History.appending(s(m), to: l) }     // 30 hours, every 5 minutes
        XCTAssertEqual(l.first!.time.timeIntervalSince(l.last!.time), -86_400, accuracy: 300)
        XCTAssertLessThanOrEqual(l.count, 24 * 12 + 1)
    }

    func testTheCountIsCapped() {
        var l: [MetricSample] = []
        for i in 0 ..< 2_000 { l = History.appending(MetricSample(time: t0.addingTimeInterval(Double(i) * 51), connections: 1), to: l, minSpacing: 50) }
        XCTAssertLessThanOrEqual(l.count, History.maxSamples)
        XCTAssertEqual(l.last?.time, t0.addingTimeInterval(1_999 * 51), "the newest is always kept")
    }

    func testAnOutOfOrderSampleIsSortedIn() {
        var l = History.appending(s(10), to: [])
        l = History.appending(s(5), to: l, minSpacing: 0)
        XCTAssertEqual(l.map(\.time), [s(5).time, s(10).time])
    }

    func testDueMeansLongEnoughSinceTheLastOne() {
        XCTAssertTrue(History.isDue(last: nil, now: t0))
        XCTAssertFalse(History.isDue(last: t0, now: t0.addingTimeInterval(20)))
        XCTAssertTrue(History.isDue(last: t0, now: t0.addingTimeInterval(60)))
        XCTAssertTrue(History.isDue(last: t0.addingTimeInterval(500), now: t0), "a clock set back does not stop sampling for hours")
    }

    // MARK: charts

    func testRangesShowOnlyTheirWindow() {
        let l = (0 ..< 200).map { s(Double($0)) }          // 200 minutes
        let now = t0.addingTimeInterval(199 * 60)
        XCTAssertEqual(History.within(l, range: .hour, now: now).count, 61)
        XCTAssertEqual(History.within(l, range: .sixHours, now: now).count, 200)
    }

    func testALongSilenceBreaksTheLine() {
        let p = History.connections([s(0), s(1), s(2), s(60), s(61)])
        XCTAssertEqual(p.map(\.segment), [0, 0, 0, 1, 1], "the hour nobody looked is a gap, not a straight line")
        XCTAssertEqual(History.connections([s(0, conns: nil), s(1)]).count, 1, "a sample without the number is skipped")
    }

    func testTheCacheHitRatioComesFromTheChangeBetweenSamples() {
        let p = History.cacheHit([s(0, hits: 1_000_000, reads: 1_000), s(1, hits: 1_000_900, reads: 1_100)])
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p[0].value, 90, accuracy: 0.001, "900 hits and 100 reads in that minute: 90 %, not the lifetime 99.9 %")
    }

    func testTheCacheHitRatioNeverInventsAValue() {
        XCTAssertTrue(History.cacheHit([s(0, hits: 100, reads: 10), s(1, hits: 150, reads: 20)]).isEmpty, "too little traffic")
        XCTAssertTrue(History.cacheHit([s(0, hits: 5_000, reads: 500), s(1, hits: 10, reads: 2)]).isEmpty, "the counters went back: a restart or a reset")
        XCTAssertTrue(History.cacheHit([s(0, hits: 1_000, reads: 100), s(30, hits: 9_000, reads: 900)]).isEmpty, "across a long gap")
        XCTAssertTrue(History.cacheHit([s(0), s(1)]).isEmpty, "no counters at all")
        XCTAssertTrue(History.cacheHit([s(0, hits: 1_000, reads: 100)]).isEmpty, "one sample is not a change")
        // after a reset the next pair is fine again
        let p = History.cacheHit([s(0, hits: 5_000, reads: 500), s(1, hits: 10, reads: 2), s(2, hits: 1_010, reads: 102)])
        XCTAssertEqual(p.count, 1); XCTAssertEqual(p[0].value, 1_000.0 / 1_100 * 100, accuracy: 0.001)
    }

    func testTheNewestConnectionLimitIsUsed() {
        XCTAssertEqual(History.maxConnections([s(0, max: 100), s(1, max: 200), s(2, max: nil)]), 200)
        XCTAssertNil(History.maxConnections([s(0, max: nil)]))
        XCTAssertNil(History.maxConnections([s(0, max: 0)]))
    }

    // MARK: trend

    private func pts(_ values: [Double]) -> [History.Point] { values.enumerated().map { .init(time: t0.addingTimeInterval(Double($0.offset) * 60), value: $0.element, segment: 0) } }

    func testATrendNeedsEnoughPointsAndARealMove() {
        XCTAssertEqual(History.trend(pts([1, 2, 3]), minChange: 1).trend, .notEnough)
        XCTAssertEqual(History.trend(pts([10, 10, 11, 10, 10, 11]), minChange: 3).trend, .steady)
        let up = History.trend(pts([10, 11, 10, 20, 22, 25]), minChange: 3)
        XCTAssertEqual(up.trend, .rising); XCTAssertEqual(up.from, 10.5); XCTAssertEqual(up.to, 23.5)
        XCTAssertEqual(History.trend(pts([50, 48, 50, 20, 22, 21]), minChange: 3).trend, .falling)
    }

    func testASmallMoveIsNotATrendEvenIfTheNumbersAreSmall() {
        XCTAssertEqual(History.trend(pts([1, 1, 1, 2, 2, 2]), minChange: 3).trend, .steady, "from 1 to 2 connections is noise")
        XCTAssertEqual(History.trend(pts([99.1, 99.0, 99.2, 98.9, 99.0, 99.1]), minChange: 2).trend, .steady)
        XCTAssertEqual(History.trend(pts([1_000, 1_000, 1_000, 1_020, 1_030, 1_020]), minChange: 3).trend, .steady, "2 % of a big number")
    }

    // MARK: the store

    @MainActor private func store(_ dir: URL, enabled: Bool = true) -> (HistoryStore, UserDefaults, String) {
        let suite = "history-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.set(enabled, forKey: HistoryStore.enabledKey)
        return (HistoryStore(url: dir.appendingPathComponent("history.json"), defaults: d, minSpacing: 50), d, suite)
    }

    @MainActor func testTheStoreKeepsSamplesAcrossARestartAndForgetsOnRequest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (st, d, suite) = store(dir); defer { d.removePersistentDomain(forName: suite) }
        let a = UUID(), b = UUID()
        let now = Date()
        st.record(MetricSample(time: now.addingTimeInterval(-120), connections: 5), for: a)
        st.record(MetricSample(time: now, connections: 7), for: a)
        st.record(MetricSample(time: now, connections: 1), for: b)
        XCTAssertEqual(st.samples(a).count, 2); XCTAssertEqual(st.sampleCount, 3)
        Thread.sleep(forTimeInterval: 0.5)       // the file is written in the background
        let again = HistoryStore(url: dir.appendingPathComponent("history.json"), defaults: d, minSpacing: 50)
        XCTAssertEqual(again.samples(a).map(\.connections), [5, 7])
        XCTAssertGreaterThan(again.fileBytes, 0)
        again.remove(a)
        XCTAssertTrue(again.samples(a).isEmpty); XCTAssertEqual(again.samples(b).count, 1)
        again.keepOnly([])
        XCTAssertEqual(again.sampleCount, 0)
    }

    @MainActor func testSwitchedOffNothingIsCollected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (st, d, suite) = store(dir, enabled: false); defer { d.removePersistentDomain(forName: suite) }
        let a = UUID()
        XCTAssertFalse(st.isDue(a), "no connection is made for a sample nobody keeps")
        st.record(MetricSample(time: Date(), connections: 5), for: a)
        XCTAssertEqual(st.sampleCount, 0)
    }

    @MainActor func testADamagedFileIsAFreshStartNotACrash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{not json".utf8).write(to: dir.appendingPathComponent("history.json"))
        let (st, d, suite) = store(dir); defer { d.removePersistentDomain(forName: suite) }
        XCTAssertEqual(st.sampleCount, 0)
        st.record(MetricSample(time: Date(), connections: 1), for: UUID())
        XCTAssertEqual(st.sampleCount, 1)
    }

    @MainActor func testTheFileIsNotInBackupsAndHoldsOnlyNumbers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (st, d, suite) = store(dir); defer { d.removePersistentDomain(forName: suite) }
        let id = UUID()
        st.record(MetricSample(time: Date(), connections: 12, maxConnections: 100, waiting: 2, cacheHits: 900, cacheReads: 100), for: id)
        Thread.sleep(forTimeInterval: 0.5)
        let url = dir.appendingPathComponent("history.json")
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(id.uuidString))
        for forbidden in ["host", "user", "SELECT", "password", "name"] { XCTAssertFalse(text.lowercased().contains(forbidden.lowercased()), forbidden) }
    }
}
