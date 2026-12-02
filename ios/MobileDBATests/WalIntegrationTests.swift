import XCTest
import PostgresNIO
@testable import MobileDBA

/// F41 against real servers (TEST_RUNNER_HOLD_WAL=1, WAL_PORT; WAL_STANDBY_PORT is a streaming standby of it when there is one): run on PostgreSQL 15, 17 and 18,
/// whose checkpoint and WAL catalogs differ.
final class WalIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database(_ key: String = "WAL_PORT") throws -> DirectDatabase {
        guard env["HOLD_WAL"] != nil, let port = env[key].flatMap(Int.init) else { throw XCTSkip("HOLD_WAL / \(key) not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "wal"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func scalar(_ sql: String) async throws -> String {
        let d = try database()
        return try await PostgresDirect.withConnection(d, password: "x") { conn in try await PostgresDirect.rows(conn, "SELECT (\(sql))::text AS v").first!["v"].decode(String.self) }
    }
    private func report(_ key: String = "WAL_PORT") async throws -> WalReport { try await DirectBackend(db: try database(key), password: "x").walReport() }
    private struct Missing: Error {}
    private func checkpoints() async throws -> CheckpointStats { guard let c = try await report().checkpoints else { throw Missing() }; return c }
    private func walCounters() async throws -> WalCounters { guard let w = try await report().wal else { throw Missing() }; return w }

    override func tearDown() async throws { if env["HOLD_WAL"] != nil { try? await exec("DROP TABLE IF EXISTS wl_t") } }

    func testTheCatalogsOfThisVersionAreRead() async throws {
        let r = try await report()
        let want = Int(try await scalar("current_setting('server_version_num')"))!
        XCTAssertEqual(r.version, want)
        XCTAssertNotNil(r.checkpoints, "checkpoint counters from \(r.version >= 170_000 ? "pg_stat_checkpointer" : "pg_stat_bgwriter")")
        XCTAssertNotNil(r.wal, "pg_stat_wal")
        XCTAssertFalse(r.inRecovery)
        XCTAssertGreaterThan(r.lsnBytes ?? 0, 0)
        let s = r.settings
        let maxWal = Int64(try await scalar("(SELECT setting FROM pg_settings WHERE name = 'max_wal_size')"))
        let timeout = Int64(try await scalar("(SELECT setting FROM pg_settings WHERE name = 'checkpoint_timeout')"))
        let level = try await scalar("current_setting('wal_level')"), comp = try await scalar("current_setting('wal_compression')")
        let bufs = Int64(try await scalar("(SELECT setting FROM pg_settings WHERE name = 'wal_buffers')"))! * 8192
        XCTAssertEqual(s.maxWalSizeMB, maxWal); XCTAssertEqual(s.checkpointTimeoutSeconds, timeout)
        XCTAssertEqual(s.walLevel, level); XCTAssertEqual(s.walCompression, comp); XCTAssertEqual(s.walBuffersBytes, bufs)
        XCTAssertTrue(s.fullPageWrites)
    }

    func testACheckpointIsCountedAsRequestedOnEveryVersion() async throws {
        let before = try await checkpoints()
        try await exec("CHECKPOINT")
        var after = before
        for _ in 0 ..< 20 where after.requested <= before.requested { try await Task.sleep(nanoseconds: 300_000_000); after = try await checkpoints() }
        XCTAssertGreaterThan(after.requested, before.requested, "a CHECKPOINT command is a requested checkpoint (the source differs by version, the answer does not)")
        XCTAssertGreaterThanOrEqual(after.total, before.total + 1)
    }

    func testWalVolumeAndTheLivePositionMoveWithWrites() async throws {
        let a = try await report(); let t0 = a.now
        try await exec("CREATE TABLE wl_t AS SELECT g, repeat('x', 400) AS pad FROM generate_series(1, 60000) g")          // about 30 MB of WAL
        try await Task.sleep(nanoseconds: 1_300_000_000)
        var b = try await report()
        for _ in 0 ..< 20 where (b.wal?.bytes ?? 0) <= (a.wal?.bytes ?? 0) { try await Task.sleep(nanoseconds: 300_000_000); b = try await report() }       // counters lag a moment
        XCTAssertGreaterThan((b.lsnBytes ?? 0) - (a.lsnBytes ?? 0), 20_000_000, "the position moved by the WAL the insert wrote")
        XCTAssertGreaterThan((b.wal?.bytes ?? 0) - (a.wal?.bytes ?? 0), 20_000_000, "and so did pg_stat_wal.wal_bytes")
        XCTAssertGreaterThan((b.wal?.records ?? 0), (a.wal?.records ?? 0))
        let rate = try XCTUnwrap(WalHealth.rate(from: (t0, a.lsnBytes ?? 0), to: (b.now, b.lsnBytes ?? 0)))
        XCTAssertGreaterThan(rate, 1_000_000, "more than a megabyte a second over those seconds")
    }

    func testFullPageImagesAppearAfterACheckpointAndAnUpdate() async throws {
        try await exec("CREATE TABLE wl_t AS SELECT g, repeat('x', 100) AS pad FROM generate_series(1, 20000) g")
        try await exec("CHECKPOINT")
        let before = try await walCounters()
        try await exec("UPDATE wl_t SET pad = repeat('y', 100)")
        var after = before
        for _ in 0 ..< 20 where after.fullPageImages <= before.fullPageImages { try await Task.sleep(nanoseconds: 300_000_000); after = try await walCounters() }
        XCTAssertGreaterThan(after.fullPageImages, before.fullPageImages, "the first change to each page after a checkpoint writes the whole page")
    }

    func testTheSampleCarriesTheWalPositionAndTheHistorySeriesIsInMiBPerMinute() async throws {
        let d = try database()
        let s1 = try await PostgresDirect.metricSample(d, password: "x")
        try await exec("CREATE TABLE wl_t AS SELECT g, repeat('x', 400) AS pad FROM generate_series(1, 60000) g")
        var s2 = try await PostgresDirect.metricSample(d, password: "x")
        let p1 = try XCTUnwrap(s1.walBytes), p2 = try XCTUnwrap(s2.walBytes)
        XCTAssertGreaterThan(p2 - p1, 20_000_000)
        s2.time = s1.time.addingTimeInterval(60)           // one minute apart, as the app would sample them
        let pts = History.walRate([s1, s2])
        XCTAssertEqual(pts.count, 1)
        XCTAssertGreaterThan(pts[0].value, 19, "about 30 MiB written in that minute")
    }

    func testAStandbyIsReadFromItsReplayPosition() async throws {
        let r = try await report("WAL_STANDBY_PORT")
        XCTAssertTrue(r.inRecovery)
        XCTAssertGreaterThan(r.lsnBytes ?? 0, 0, "the replay position, not an error")
        XCTAssertNotNil(r.checkpoints, "a standby counts restartpoints in the same view")
    }

    func testTheGateRefusesOracle() async throws {
        var d = try database(); d.kind = .oracle
        do { _ = try await DirectBackend(db: d, password: "x").walReport(); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}
