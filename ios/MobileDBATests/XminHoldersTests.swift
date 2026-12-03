import XCTest
import PostgresNIO
@testable import MobileDBA

/// F49: the rules (pure) and the catalogs (real server, TEST_RUNNER_HOLD_XMIN=1, XMIN_PORT; trust authentication).
final class XminHoldersTests: XCTestCase {
    private func holder(_ kind: XminHolderKind, age: Int64? = 1000, secs: Double? = nil, idle: Bool = false, active: Bool? = nil, title: String = "T") -> XminHolder {
        XminHolder(kind: kind, title: title, detail: nil, xminAge: age, seconds: secs, idleInTransaction: idle, active: active, statement: nil)
    }
    private func report(_ h: [XminHolder]) -> XminReport { XminReport(holders: h, limited: false, preparedAllowed: true) }
    private func f(_ h: [XminHolder]) -> [HealthIssue] { XminRules.findings(report(h)) }

    func testNothingOldNothingToSay() {
        XCTAssertTrue(f([holder(.backend, secs: 30), holder(.slot, age: 5000, active: true), holder(.standby, age: 100), holder(.prepared, secs: 60)]).isEmpty)
    }
    func testAnIdleTransactionIsAWarningThenCritical() {
        XCTAssertTrue(f([holder(.backend, secs: 600, idle: true)]).isEmpty, "ten minutes is normal")
        XCTAssertEqual(f([holder(.backend, secs: 1200, idle: true)]).first?.severity, .warning)
        XCTAssertEqual(f([holder(.backend, secs: 7200, idle: true)]).first?.severity, .critical)
        XCTAssertTrue(f([holder(.backend, secs: 3600, idle: false)]).isEmpty, "an hour of work is not idle")
        XCTAssertEqual(f([holder(.backend, secs: 5 * 3600, idle: false)]).first?.severity, .warning, "a very long transaction is")
    }
    func testAPreparedTransactionIsReportedAfterAnHour() {
        XCTAssertTrue(f([holder(.prepared, secs: 1800)]).isEmpty)
        XCTAssertEqual(f([holder(.prepared, secs: 7200)]).first?.severity, .warning)
        let c = f([holder(.prepared, secs: 90_000)])
        XCTAssertEqual(c.first?.severity, .critical); XCTAssertTrue(c[0].text.contains("nothing finishes it by itself"))
    }
    func testSlotsAndStandbysByTheAgeOfTheirHorizon() {
        XCTAssertEqual(f([holder(.slot, age: 20_000_000, active: false)]).first?.severity, .warning)
        XCTAssertTrue(f([holder(.slot, age: 20_000_000, active: false)])[0].text.contains("nobody is reading it"))
        XCTAssertEqual(f([holder(.slot, age: 200_000_000, active: true)]).first?.severity, .critical)
        XCTAssertEqual(f([holder(.standby, age: 20_000_000)]).first?.severity, .warning)
        XCTAssertEqual(f([holder(.standby, age: 200_000_000)]).first?.severity, .critical)
    }
    func testAHorizonNearWraparoundIsCriticalWhoeverHoldsIt() {
        let x = f([holder(.backend, age: 1_200_000_000, secs: 10)])
        XCTAssertEqual(x.count, 1); XCTAssertEqual(x[0].severity, .critical); XCTAssertTrue(x[0].text.contains("wraparound"))
    }
    func testWorstFirst() {
        let x = f([holder(.backend, secs: 1200, idle: true), holder(.prepared, secs: 90_000)])
        XCTAssertEqual(x.map(\.severity), [.critical, .warning])
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_XMIN"] != nil, let port = env["XMIN_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_XMIN / XMIN_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "xmin"
        return d
    }

    func testAnOpenTransactionIsFoundAndAPlainUserIsToldItSeesLess() async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { holder in
            _ = try await PostgresDirect.rows(holder, "BEGIN")
            _ = try await PostgresDirect.rows(holder, "SELECT txid_current()")
            let pid = try await PostgresDirect.rows(holder, "SELECT pg_backend_pid()::int8 AS p").first!["p"].decode(Int64.self)
            try await Task.sleep(nanoseconds: 1_200_000_000)
            let r = try await DirectBackend(db: d, password: "x").xminReport()
            let mine = try XCTUnwrap(r.holders.first { $0.title.hasPrefix("Session \(pid)") }, r.holders.map(\.title).joined(separator: ", "))
            XCTAssertEqual(mine.kind, .backend); XCTAssertTrue(mine.idleInTransaction, mine.detail ?? "")
            XCTAssertGreaterThanOrEqual(mine.seconds ?? 0, 1); XCTAssertNotNil(mine.xminAge)
            XCTAssertFalse(r.limited, "a superuser sees everything")
            _ = try await PostgresDirect.rows(holder, "ROLLBACK")
        }
        let after = try await DirectBackend(db: d, password: "x").xminReport()
        XCTAssertFalse(after.holders.contains { $0.kind == .backend && $0.idleInTransaction }, "closed: gone from the list")
    }

    override func tearDown() async throws {
        guard env["HOLD_XMIN"] != nil, let d = try? database() else { return }
        try? await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, "ROLLBACK PREPARED 'xmin_t''1'") }
        try? await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, "DROP ROLE IF EXISTS xmin_plain") }
    }

    func testAPlainUserIsToldItSeesLess() async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { c in
            _ = try? await PostgresDirect.rows(c, "DROP ROLE IF EXISTS xmin_plain"); _ = try await PostgresDirect.rows(c, "CREATE ROLE xmin_plain LOGIN")
        }
        var plain = d; plain.username = "xmin_plain"
        let r = try await DirectBackend(db: plain, password: "x").xminReport()
        XCTAssertTrue(r.limited)
    }

    func testAPreparedTransactionIsFoundWithItsStatementWhenTheServerAllowsThem() async throws {
        let d = try database()
        let allowed = try await PostgresDirect.withConnection(d, password: "x") { c in try await PostgresDirect.rows(c, "SELECT current_setting('max_prepared_transactions')::int AS n").first!["n"].decode(Int.self) }
        if allowed == 0 { throw XCTSkip("max_prepared_transactions = 0 on this server") }
        try await PostgresDirect.withConnection(d, password: "x") { c in
            _ = try await PostgresDirect.rows(c, "BEGIN"); _ = try await PostgresDirect.rows(c, "SELECT txid_current()"); _ = try await PostgresDirect.rows(c, "PREPARE TRANSACTION 'xmin_t''1'")
        }
        let r = try await DirectBackend(db: d, password: "x").xminReport()
        let p = try XCTUnwrap(r.holders.first { $0.kind == .prepared })
        XCTAssertEqual(p.statement, "ROLLBACK PREPARED 'xmin_t''1';", "the gid is quoted")
        XCTAssertTrue(r.preparedAllowed)
    }
}
