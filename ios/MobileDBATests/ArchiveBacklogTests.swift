import XCTest
import PostgresNIO
@testable import MobileDBA

/// F70 against a real server that archives (TEST_RUNNER_HOLD_ARCH=1, ARCH_PORT, ARCH_STOP = a file whose existence makes archive_command fail; archive_mode = on).
final class ArchiveBacklogTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_ARCH"] != nil, let port = env["ARCH_PORT"].flatMap(Int.init), env["ARCH_STOP"] != nil else { throw XCTSkip("HOLD_ARCH / ARCH_PORT / ARCH_STOP not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "arch"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    override func tearDown() async throws { if let stop = env["ARCH_STOP"] { try? FileManager.default.removeItem(atPath: stop) } }

    func testTheBacklogGrowsWhenArchivingStopsAndShrinksWhenItResumes() async throws {
        let d = try database(), stop = try XCTUnwrap(env["ARCH_STOP"])
        try? FileManager.default.removeItem(atPath: stop)
        try await exec("SELECT pg_switch_wal()")
        var base: Int64?
        for _ in 0 ..< 30 { base = try await PostgresRisks.report(d, password: "x").risks.archiveBacklogSegments; if let b = base, b <= 2 { break }; try await Task.sleep(nanoseconds: 500_000_000) }
        XCTAssertLessThanOrEqual(base ?? 99, 2, "archiving works: no backlog")
        let clean = try await PostgresRisks.report(d, password: "x"); XCTAssertTrue(clean.issues.filter { $0.text.contains("waiting to be archived") }.isEmpty)

        FileManager.default.createFile(atPath: stop, contents: Data())       // archive_command now fails
        for _ in 0 ..< 25 { try await exec("CREATE TABLE IF NOT EXISTS arch_t (a int)"); try await exec("INSERT INTO arch_t VALUES (1)"); try await exec("SELECT pg_switch_wal()") }
        var backlog: Int64 = 0
        for _ in 0 ..< 20 { backlog = try await PostgresRisks.report(d, password: "x").risks.archiveBacklogSegments ?? 0; if backlog >= 20 { break }; try await Task.sleep(nanoseconds: 500_000_000) }
        XCTAssertGreaterThanOrEqual(backlog, 20, "25 segments written, none archived")
        let r = try await PostgresRisks.report(d, password: "x")
        XCTAssertTrue(r.issues.contains { $0.text.contains("WAL segments") && $0.text.contains("waiting to be archived") }, r.issues.map(\.text).joined(separator: "\n"))
        XCTAssertEqual(r.risks.walSegmentBytes, 16_777_216)

        try? FileManager.default.removeItem(atPath: stop)                    // archiving works again: the backlog drains
        var after: Int64 = 99
        for _ in 0 ..< 60 { after = try await PostgresRisks.report(d, password: "x").risks.archiveBacklogSegments ?? 99; if after <= 2 { break }; try await Task.sleep(nanoseconds: 1_000_000_000) }
        XCTAssertLessThanOrEqual(after, 2, "caught up again")
        try? await exec("DROP TABLE IF EXISTS arch_t")
    }

    func testAServerThatDoesNotArchiveHasNoBacklogFigure() async throws {
        guard env["HOLD_ARCH"] != nil, let port = env["ARCH_OFF_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_ARCH / ARCH_OFF_PORT not set") }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "noarch"
        let off = try await PostgresRisks.report(d, password: "x"); XCTAssertNil(off.risks.archiveBacklogSegments, "archive_mode off: nothing to measure")
    }
}
