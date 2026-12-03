import XCTest
import PostgresNIO
@testable import MobileDBA

/// F58: the rules (pure) and pg_stat_io on a real server (TEST_RUNNER_HOLD_IO=1, IO_PORT; PostgreSQL 16+; on an older one the tool says so: IO_OLD_PORT).
final class IOStatsTests: XCTestCase {
    private func row(_ bt: String, reads: Int64 = 100, writes: Int64 = 100, hits: Int64 = 1000, fsyncs: Int64 = 0) -> PGIORow {
        PGIORow(backendType: bt, reads: reads, writes: writes, hits: hits, evictions: 0, extends: 0, fsyncs: fsyncs, readMs: 0, writeMs: 0)
    }
    private func report(client: Int64, all: Int64, rows: [PGIORow]? = nil, timing: Bool = true) -> IOReport {
        IOReport(rows: rows ?? [row("client backend")], clientRelationWrites: client, allRelationWrites: all, trackIOTiming: timing, statsReset: nil, serverVersion: "17.0")
    }

    func testWhenTheCheckpointerAndWriterDoTheWritingThereIsNothingToSay() {
        XCTAssertTrue(IORules.findings(report(client: 100, all: 100_000)).isEmpty)
    }
    func testBackendsDoingTheWritesThemselvesIsAWarningThenCritical() {
        let w = IORules.findings(report(client: 40_000, all: 100_000)); XCTAssertEqual(w.first?.severity, .warning); XCTAssertTrue(w[0].text.contains("40 %"), w[0].text)
        XCTAssertEqual(IORules.findings(report(client: 80_000, all: 100_000)).first?.severity, .critical)
        XCTAssertTrue(IORules.findings(report(client: 90, all: 100)).isEmpty, "too few writes to say anything")
    }
    func testBackendFsyncsAreReported() {
        let f = IORules.findings(report(client: 0, all: 0, rows: [row("client backend", fsyncs: 3)]))
        XCTAssertEqual(f.first?.severity, .warning); XCTAssertTrue(f[0].text.contains("3 times"))
        XCTAssertTrue(IORules.findings(report(client: 0, all: 0, rows: [row("checkpointer", fsyncs: 50)])).isEmpty, "the checkpointer is meant to fsync")
    }
    func testTimingOffIsAnInformationNotAProblem() {
        let f = IORules.findings(report(client: 0, all: 0, timing: false))
        XCTAssertEqual(f.map(\.severity), [.ok]); XCTAssertTrue(f[0].text.contains("track_io_timing"))
        XCTAssertTrue(IORules.findings(report(client: 0, all: 0, rows: [], timing: false)).isEmpty)
    }
    func testWorstFirst() {
        let f = IORules.findings(report(client: 80_000, all: 100_000, rows: [row("client backend", fsyncs: 1)], timing: false))
        XCTAssertEqual(f.map(\.severity), [.critical, .warning, .ok])
    }

    private let env = ProcessInfo.processInfo.environment
    private func database(_ key: String) throws -> DirectDatabase {
        guard env["HOLD_IO"] != nil, let port = env[key].flatMap(Int.init) else { throw XCTSkip("HOLD_IO / \(key) not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "io"
        return d
    }

    func testARealServerReportsItsProcessesAndTheirReadsAndWrites() async throws {
        let d = try database("IO_PORT")
        try await PostgresDirect.withConnection(d, password: "x") { c in
            _ = try await PostgresDirect.rows(c, "DROP TABLE IF EXISTS io_t"); _ = try await PostgresDirect.rows(c, "CREATE TABLE io_t AS SELECT g, md5(g::text) FROM generate_series(1, 50000) g")
            _ = try await PostgresDirect.rows(c, "SELECT count(*) FROM io_t"); _ = try await PostgresDirect.rows(c, "CHECKPOINT"); _ = try await PostgresDirect.rows(c, "DROP TABLE io_t")
        }
        let r = try await DirectBackend(db: d, password: "x").ioReport()
        let client = try XCTUnwrap(r.rows.first { $0.backendType == "client backend" }, r.rows.map(\.backendType).joined(separator: ", "))
        XCTAssertGreaterThan(client.hits + client.reads, 0)
        XCTAssertTrue(r.rows.contains { $0.backendType == "checkpointer" && $0.writes > 0 }, "the checkpoint wrote buffers")
        XCTAssertGreaterThanOrEqual(r.allRelationWrites, r.clientRelationWrites)
        XCTAssertFalse(r.serverVersion.isEmpty)
    }

    func testAnOlderServerSaysWhatItNeeds() async throws {
        let d = try database("IO_OLD_PORT")
        do { _ = try await DirectBackend(db: d, password: "x").ioReport(); XCTFail("PostgreSQL 15 has no pg_stat_io") }
        catch { XCTAssertTrue(error.localizedDescription.contains("PostgreSQL 16 or later"), error.localizedDescription) }
    }
}
