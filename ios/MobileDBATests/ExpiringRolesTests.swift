import XCTest
import PostgresNIO
@testable import MobileDBA

/// F67 against a real catalog (TEST_RUNNER_HOLD_EXPIRY=1, EXPIRY_PORT; trust authentication).
final class ExpiringRolesTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_EXPIRY"] != nil, let port = env["EXPIRY_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_EXPIRY / EXPIRY_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "expiry"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let roles = ["ex_soon", "ex_week", "ex_past", "ex_old", "ex_far", "ex_inf", "ex_group", "ex_none"]
    private func cleanUp() async { guard env["HOLD_EXPIRY"] != nil else { return }; for r in roles { try? await exec("DROP ROLE IF EXISTS \(r)") } }
    override func tearDown() async throws { await cleanUp() }

    func testOnlyLoginRolesWithAnExpiryInTheWindowAreFound() async throws {
        _ = try database(); await cleanUp()
        try await exec("CREATE ROLE ex_soon LOGIN VALID UNTIL '\(iso(2))'"); try await exec("CREATE ROLE ex_week LOGIN VALID UNTIL '\(iso(10))'")
        try await exec("CREATE ROLE ex_past LOGIN VALID UNTIL '\(iso(-3))'"); try await exec("CREATE ROLE ex_old LOGIN VALID UNTIL '\(iso(-90))'")
        try await exec("CREATE ROLE ex_far LOGIN VALID UNTIL '\(iso(60))'"); try await exec("CREATE ROLE ex_inf LOGIN VALID UNTIL 'infinity'")
        try await exec("CREATE ROLE ex_group NOLOGIN VALID UNTIL '\(iso(2))'"); try await exec("CREATE ROLE ex_none LOGIN")
        let r = try await PostgresRisks.report(try database(), password: "x")
        let mine = (r.risks.expiringRoles ?? []).filter { $0.name.hasPrefix("ex_") }
        XCTAssertEqual(Set(mine.map(\.name)), ["ex_soon", "ex_week", "ex_past"], "found: \(mine.map(\.name).sorted())")
        XCTAssertEqual(mine.first { $0.name == "ex_soon" }?.secondsLeft ?? 0, 2 * 86_400, accuracy: 3600)
        XCTAssertLessThan(mine.first { $0.name == "ex_past" }?.secondsLeft ?? 0, 0)
        XCTAssertEqual(mine.first?.name, "ex_past", "soonest (the most overdue) first")
        let texts = r.issues.map(\.text).joined(separator: "\n")
        XCTAssertTrue(texts.contains("expires in") && texts.contains("expired"), texts)
        let dot = try await PostgresHealth.statusIssues(try database(), password: "x", limits: .standard)
        XCTAssertTrue(dot.contains { $0.text.contains("ex_soon") && $0.severity == .critical }, "reaches the dot: critical within three days")
    }
    private func iso(_ days: Double) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: Date().addingTimeInterval(days * 86_400)) }
}
