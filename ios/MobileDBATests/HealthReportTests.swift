import XCTest
import PostgresNIO
@testable import MobileDBA

/// F60: the report runner and the Markdown (pure, with stand-in checks) and the real checks against a server (TEST_RUNNER_HOLD_REPORT=1, REPORT_PORT, REPORT_OLD=1 for PostgreSQL 15).
final class HealthReportTests: XCTestCase {
    private struct Boom: LocalizedError { var errorDescription: String? { "permission denied for view pg_foo\nsecond line" } }
    private let date = ISO8601DateFormatter().date(from: "2026-12-04T10:30:00Z")!

    func testASectionNeedsAttentionOnlyForWarningsAndWorse() {
        XCTAssertEqual(HealthReport.section("A", []).status, .ok)
        XCTAssertEqual(HealthReport.section("A", [ReportLine(severity: .ok, text: "note")]).status, .ok, "a note is not a problem")
        XCTAssertEqual(HealthReport.section("A", [ReportLine(severity: .warning, text: "w")]).status, .attention)
    }
    func testFailingChecksSayWhyAndTheOthersStillRunInReportOrder() async {
        let checks = [ReportCheck(title: "One") { [ReportLine(severity: .warning, text: "w1")] }, ReportCheck(title: "Two") { throw Boom() },
                      ReportCheck(title: "Three") { [] }, ReportCheck(title: "Four") { [ReportLine(severity: .critical, text: "c4")] }]
        let r = await HealthReport.run(checks, width: 2)
        XCTAssertEqual(r.map(\.title), ["One", "Two", "Three", "Four"], "report order, not completion order")
        XCTAssertEqual(r[1].status, .notChecked("permission denied for view pg_foo"), "the first line of the error only")
        XCTAssertEqual(r[0].status, .attention); XCTAssertEqual(r[2].status, .ok); XCTAssertEqual(r[3].lines.first?.severity, .critical)
    }
    func testNoMoreThanTheGivenNumberRunAtOnce() async {
        final class Counter: @unchecked Sendable { let l = NSLock(); var now = 0, peak = 0
            func enter() { l.lock(); now += 1; peak = max(peak, now); l.unlock() }; func leave() { l.lock(); now -= 1; l.unlock() } }
        let c = Counter()
        let checks = (0 ..< 10).map { i in ReportCheck(title: "c\(i)") { c.enter(); try await Task.sleep(nanoseconds: 30_000_000); c.leave(); return [] } }
        _ = await HealthReport.run(checks, width: 3)
        XCTAssertLessThanOrEqual(c.peak, 3); XCTAssertGreaterThanOrEqual(c.peak, 2, "and they do run side by side")
    }
    func testProgressIsReportedForEverySection() async {
        final class Seen: @unchecked Sendable { let l = NSLock(); var names: [String] = []; func add(_ n: String) { l.lock(); names.append(n); l.unlock() } }
        let seen = Seen()
        _ = await HealthReport.run([ReportCheck(title: "A") { [] }, ReportCheck(title: "B") { throw Boom() }], progress: { seen.add($0.title) })
        XCTAssertEqual(Set(seen.names), ["A", "B"])
    }
    func testTheMarkdownHasASummaryAndEachSection() {
        let sections = [HealthReport.section("Risks", [ReportLine(severity: .warning, text: "Invalid index x"), ReportLine(severity: .critical, text: "Slot s lost WAL")]),
                        HealthReport.section("Bloat", []), ReportSection(title: "I/O", lines: [], status: .notChecked("needs PostgreSQL 16")),
                        HealthReport.section("Config", [ReportLine(severity: .ok, text: "a note\nwith two lines")])]
        let md = HealthReport.markdown(name: "Orders PG", version: "17.2", date: date, sections: sections)
        XCTAssertTrue(md.hasPrefix("# Database report: Orders PG\n"))
        XCTAssertTrue(md.contains("- PostgreSQL 17.2")); XCTAssertTrue(md.contains("1 critical, 1 warning in 1 of 4 areas; 1 could not be checked"), md)
        XCTAssertTrue(md.contains("## Risks\n\n- **Critical:** Slot s lost WAL\n- **Warning:** Invalid index x\n"), "worst first")
        XCTAssertTrue(md.contains("## Bloat\n\nNothing needs attention.")); XCTAssertTrue(md.contains("_Not checked: needs PostgreSQL 16_"))
        XCTAssertTrue(md.contains("- Note: a note with two lines"), "a line break in a finding cannot break the list")
        XCTAssertTrue(md.contains("Read-only: nothing was changed."))
    }
    func testAllClearReadsAllClear() {
        let md = HealthReport.markdown(name: "x", version: nil, date: date, sections: [HealthReport.section("A", []), HealthReport.section("B", [])])
        XCTAssertTrue(md.contains("0 critical, 0 warnings in 0 of 2 areas\n"), md); XCTAssertFalse(md.contains("PostgreSQL "))
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    override func tearDown() async throws {
        guard env["HOLD_REPORT"] != nil, let port = env["REPORT_PORT"].flatMap(Int.init) else { return }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"
        try? await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, "DROP TABLE IF EXISTS rp_t CASCADE") }
    }

    func testEveryRealCheckRunsAndAFindingFromTheServerIsInTheReport() async throws {
        guard env["HOLD_REPORT"] != nil, let port = env["REPORT_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_REPORT / REPORT_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "report"
        func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(d, password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
        try await exec("DROP TABLE IF EXISTS rp_t CASCADE"); try await exec("CREATE TABLE rp_t (id serial PRIMARY KEY)"); try await exec("SELECT setval('rp_t_id_seq', 2100000000)")

        let backend = DirectBackend(db: d, password: "x")
        let checks = HealthReport.checks(backend: backend, limits: d.limits)
        XCTAssertEqual(checks.map(\.title), ["Risks", "Autovacuum and wraparound", "What holds vacuum back", "Bloat", "Indexes", "Sequences", "Planner statistics", "Partitions", "Databases", "WAL and checkpoints",
                                             "Logical replication", "Extensions", "Security", "Configuration advice", "I/O"])
        let sections = await HealthReport.run(checks)
        XCTAssertEqual(sections.count, checks.count)
        for s in sections {
            if case let .notChecked(why) = s.status { XCTAssertTrue(s.title == "I/O" && env["REPORT_OLD"] != nil && why.contains("PostgreSQL 16 or later"), "\(s.title) could not be checked: \(why)") }
        }
        let seq = try XCTUnwrap(sections.first { $0.title == "Sequences" })
        XCTAssertEqual(seq.status, .attention); XCTAssertTrue(seq.lines.contains { $0.text.contains("rp_t_id_seq") }, seq.lines.map(\.text).joined())
        XCTAssertTrue(try XCTUnwrap(sections.first { $0.title == "Configuration advice" }).lines.contains { $0.text.contains("log_min_duration_statement") })
        let md = HealthReport.markdown(name: "report", version: "x", date: Date(), sections: sections)
        XCTAssertTrue(md.contains("rp_t_id_seq") && md.contains("## Security") && md.contains("## I/O"))
    }
}
