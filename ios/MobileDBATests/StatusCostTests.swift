import XCTest
@testable import MobileDBA

/// The status dot runs on every poll for every database: its cost must stay small (TEST_RUNNER_HOLD_COST=1, COST_PORT; trust authentication).
final class StatusCostTests: XCTestCase {
    func testTheStatusCheckStaysFastOnALocalServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HOLD_COST"] != nil, let port = env["COST_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_COST / COST_PORT not set") }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "cost"
        _ = try await PostgresHealth.statusIssues(d, password: "x", limits: .standard)          // warm up
        let start = Date()
        for _ in 0 ..< 10 { _ = try await PostgresHealth.statusIssues(d, password: "x", limits: .standard) }
        let each = Date().timeIntervalSince(start) / 10
        print("STATUS-COST seconds per check: \(String(format: "%.3f", each))")
        XCTAssertLessThan(each, 1.0, "a status check took \(each) s on a local server: one connection and about twenty small queries should be far faster")
    }
}
