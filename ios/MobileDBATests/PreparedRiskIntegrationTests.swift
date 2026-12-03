import XCTest
import PostgresNIO
@testable import MobileDBA

/// F62 against a real server that allows prepared transactions (TEST_RUNNER_HOLD_PREP=1, PREP_PORT; max_prepared_transactions > 0; trust authentication).
final class PreparedRiskIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_PREP"] != nil, let port = env["PREP_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_PREP / PREP_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "prep"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    override func tearDown() async throws {
        guard env["HOLD_PREP"] != nil else { return }
        for g in ["rp_one", "rp_two"] { try? await exec("ROLLBACK PREPARED '\(g)'") }
    }

    func testThePreparedTransactionsAreCountedAndTheOldestIsMeasured() async throws {
        let d = try database()
        let none = try await PostgresRisks.report(d, password: "x")
        XCTAssertEqual(none.risks.preparedCount, 0); XCTAssertNil(none.risks.oldestPreparedSeconds, "no prepared transaction: nothing")
        for g in ["rp_one", "rp_two"] {
            try await PostgresDirect.withConnection(d, password: "x") { c in
                _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "SELECT txid_current()"); _ = try await PostgresDirect.rows(c, "PREPARE TRANSACTION '\(g)'")
            }
            try await Task.sleep(nanoseconds: 1_100_000_000)
        }
        let r = try await PostgresRisks.report(d, password: "x")
        XCTAssertEqual(r.risks.preparedCount, 2)
        XCTAssertGreaterThanOrEqual(r.risks.oldestPreparedSeconds ?? 0, 1.0, "the older of the two")
        XCTAssertTrue(r.issues.filter { $0.text.contains("prepared transaction") }.isEmpty, "seconds old is not a finding")
        // judged with the age a real orphan would have
        var old = r.risks; old.oldestPreparedSeconds = 2 * 86_400
        XCTAssertEqual(PostgresRisks.assess(old).first { $0.text.contains("prepared transaction") }?.severity, .critical)
    }
}
