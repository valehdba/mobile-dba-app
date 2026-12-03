import XCTest
import PostgresNIO
@testable import MobileDBA

/// F65 against a real catalog (TEST_RUNNER_HOLD_AVOFF=1, AVOFF_PORT; trust authentication).
final class AutovacuumOffTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_AVOFF"] != nil, let port = env["AVOFF_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_AVOFF / AVOFF_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "avoff"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let names = ["av_off", "av_off_toast", "av_on", "av_tuned", "av_mv_off"]
    private func cleanUp() async { guard env["HOLD_AVOFF"] != nil else { return }; for t in names { try? await exec("DROP TABLE IF EXISTS \(t)"); try? await exec("DROP MATERIALIZED VIEW IF EXISTS \(t)") } }
    override func tearDown() async throws { await cleanUp() }

    func testOnlyTablesThatReallySwitchedAutovacuumOffAreFound() async throws {
        _ = try database(); await cleanUp()
        try await exec("CREATE TABLE av_off (a int) WITH (autovacuum_enabled = false)")
        try await exec("CREATE TABLE av_off_toast (a int, b text) WITH (toast.autovacuum_enabled = off)")
        try await exec("CREATE TABLE av_on (a int) WITH (autovacuum_enabled = true)")
        try await exec("CREATE TABLE av_tuned (a int) WITH (autovacuum_vacuum_scale_factor = 0.01, fillfactor = 80)")
        try await exec("CREATE MATERIALIZED VIEW av_mv_off WITH (autovacuum_enabled = false) AS SELECT 1 AS a")
        let r = try await PostgresRisks.report(try database(), password: "x")
        let off = Set((r.risks.autovacuumOff ?? []).filter { $0.hasPrefix("public.av_") })
        XCTAssertEqual(off, ["public.av_off", "public.av_off_toast", "public.av_mv_off"], "found: \(off.sorted())")
        let issue = try XCTUnwrap(r.issues.first { $0.text.contains("Autovacuum is switched off") }, r.issues.map(\.text).joined())
        XCTAssertEqual(issue.severity, .warning)
        // and it reaches the status dot
        let dot = try await PostgresHealth.statusIssues(try database(), password: "x", limits: .standard)
        XCTAssertTrue(dot.contains { $0.text.contains("Autovacuum is switched off") })
        try await exec("ALTER TABLE av_off SET (autovacuum_enabled = true)"); try await exec("ALTER TABLE av_off_toast SET (toast.autovacuum_enabled = true)"); try await exec("ALTER MATERIALIZED VIEW av_mv_off SET (autovacuum_enabled = true)")
        let after = try await PostgresRisks.report(try database(), password: "x")
        XCTAssertTrue((after.risks.autovacuumOff ?? []).filter { $0.hasPrefix("public.av_") }.isEmpty, "switched on again: gone")
    }
}
