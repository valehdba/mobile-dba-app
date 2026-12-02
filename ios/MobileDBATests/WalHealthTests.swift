import XCTest
@testable import MobileDBA

/// F41: what is said about checkpoints and WAL, the live rate, and the WAL series of the history. Pure; the real catalogs are in WalIntegrationTests.
final class WalHealthTests: XCTestCase {
    private func report(timed: Int64 = 100, requested: Int64 = 0, records: Int64 = 1_000_000, fpi: Int64 = 100_000, full: Int64 = 0, settings: WalSettings = WalSettings(), checkpoints: Bool = true) -> WalReport {
        WalReport(version: 170_000, checkpoints: checkpoints ? CheckpointStats(timed: timed, requested: requested, writeMs: 5_000, syncMs: 100, buffersWritten: 1_000, statsReset: nil) : nil,
                  wal: WalCounters(records: records, fullPageImages: fpi, bytes: 5 << 30, buffersFull: full, statsReset: nil), settings: settings, lsnBytes: 1 << 40, inRecovery: false, now: Date())
    }

    func testAHealthyServerHasNothingToSay() {
        XCTAssertTrue(WalHealth.findings(report()).isEmpty)
    }

    func testForcedCheckpointsAreCalledOutAtTwoLevelsAndOnlyWithEnoughOfThem() {
        let some = WalHealth.findings(report(timed: 70, requested: 30))
        XCTAssertEqual(some.first?.severity, .warning)
        XCTAssertTrue(some[0].text.contains("30 % of the last 100 checkpoints") && some[0].text.contains("a little small"), some[0].text)
        let most = WalHealth.findings(report(timed: 20, requested: 80))
        XCTAssertTrue(most[0].text.contains("80 %") && most[0].text.contains("Raise max_wal_size") && most[0].text.contains("1 GiB"), most[0].text)
        XCTAssertTrue(WalHealth.findings(report(timed: 85, requested: 15)).isEmpty, "15 % is normal")
        XCTAssertTrue(WalHealth.findings(report(timed: 1, requested: 9)).isEmpty, "ten checkpoints say nothing about a ratio")
        XCTAssertTrue(WalHealth.findings(report(checkpoints: false)).isEmpty)
    }

    func testFullPageImagesSuggestCompressionOnlyWhereItIsOffAndAreOnlyAnInfo() {
        let f = WalHealth.findings(report(records: 100_000, fpi: 60_000))
        XCTAssertEqual(f.first?.severity, .ok)
        XCTAssertTrue(f[0].text.contains("60 % of WAL records are full-page images") && f[0].text.contains("wal_compression is off"), f[0].text)
        var s = WalSettings(); s.walCompression = "lz4"
        XCTAssertTrue(WalHealth.findings(report(records: 100_000, fpi: 60_000, settings: s))[0].text.contains("wal_compression is lz4."))
        XCTAssertTrue(WalHealth.findings(report(records: 100_000, fpi: 20_000)).isEmpty, "20 % is ordinary")
        XCTAssertTrue(WalHealth.findings(report(records: 5_000, fpi: 4_000)).isEmpty, "too few records to say")
        var off = WalSettings(); off.fullPageWrites = false
        XCTAssertFalse(WalHealth.findings(report(records: 100_000, fpi: 60_000, settings: off)).contains { $0.text.contains("full-page images") }, "none are written when full_page_writes is off")
    }

    func testWalBuffersAndTheSettings() {
        XCTAssertTrue(WalHealth.findings(report(full: 50_000)).contains { $0.severity == .warning && $0.text.contains("WAL buffers were full") })
        XCTAssertTrue(WalHealth.findings(report(full: 500)).isEmpty)
        var s = WalSettings(); s.checkpointTimeoutSeconds = 30
        XCTAssertTrue(WalHealth.findings(report(settings: s)).contains { $0.text.contains("checkpoint_timeout is 30s") })
        var danger = WalSettings(); danger.fullPageWrites = false
        let f = WalHealth.findings(report(settings: danger))
        XCTAssertEqual(f.first?.severity, .critical, "worst first")
        XCTAssertTrue(f[0].text.contains("full_page_writes is off"))
    }

    func testTheLiveRate() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(WalHealth.rate(from: (t, 1_000), to: (t.addingTimeInterval(5), 1_000 + 5 * 1_048_576)) ?? 0, 1_048_576, accuracy: 0.001)
        XCTAssertNil(WalHealth.rate(from: (t, 1_000), to: (t.addingTimeInterval(0.2), 5_000)), "no time passed")
        XCTAssertNil(WalHealth.rate(from: (t, 9_000), to: (t.addingTimeInterval(5), 1_000)), "a position that went back")
        XCTAssertEqual(WalHealth.rate(from: (t, 7), to: (t.addingTimeInterval(10), 7)) ?? -1, 0, "an idle server writes nothing")
    }

    func testCheckpointFractionsAndSizesInWords() {
        XCTAssertEqual(CheckpointStats(timed: 3, requested: 1, writeMs: nil, syncMs: nil, buffersWritten: nil, statsReset: nil).requestedFraction, 0.25)
        XCTAssertEqual(CheckpointStats(timed: 0, requested: 0, writeMs: nil, syncMs: nil, buffersWritten: nil, statsReset: nil).requestedFraction, 0)
        XCTAssertEqual(WalHealth.sizeText(1 << 30), "1 GiB"); XCTAssertEqual(WalHealth.sizeText(80 << 20), "80 MiB")
    }

    // MARK: the history series

    private func sample(_ t: Double, _ wal: Int64?) -> MetricSample { var s = MetricSample(time: Date(timeIntervalSince1970: 1_800_000_000 + t)); s.walBytes = wal; return s }

    func testWalPerMinuteBetweenSamples() {
        let pts = History.walRate([sample(0, 0), sample(60, 60 << 20), sample(120, 60 << 20), sample(180, 240 << 20)])
        XCTAssertEqual(pts.map { Int($0.value.rounded()) }, [60, 0, 180], "MiB per minute: a quiet minute is a real zero")
    }

    func testNoPointWhereItCannotBeSaid() {
        XCTAssertTrue(History.walRate([sample(0, 100), sample(5, 900)]).isEmpty, "samples seconds apart")
        XCTAssertTrue(History.walRate([sample(0, 100), sample(3_600, 900)]).isEmpty, "a long gap: the app was closed")
        XCTAssertTrue(History.walRate([sample(0, 900), sample(60, 100)]).isEmpty, "the position went back: a restored or promoted server")
        XCTAssertTrue(History.walRate([sample(0, nil), sample(60, 100)]).isEmpty, "no position read")
    }

    func testOldSamplesWithoutAWalPositionStillLoad() throws {
        XCTAssertNil(try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":1800000000,"c":3}"#.utf8)).walBytes)
        XCTAssertEqual(try JSONDecoder().decode(MetricSample.self, from: Data(#"{"t":1800000000,"l":77}"#.utf8)).walBytes, 77)
    }
}
