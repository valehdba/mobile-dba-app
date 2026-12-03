import XCTest
import PostgresNIO
@testable import MobileDBA

/// F54: the bound parser and the rules (pure) and a real catalog (TEST_RUNNER_HOLD_PARTS=1, PARTS_PORT; trust authentication).
final class PartitionsTests: XCTestCase {
    private func utc(_ s: String) -> Date { PartitionRules.parseDate(s)! }

    func testTheUpperBoundOfADateRange() {
        XCTAssertEqual(PartitionRules.upperDate("FOR VALUES FROM ('2026-01-01') TO ('2026-02-01')"), utc("2026-02-01"))
        XCTAssertEqual(PartitionRules.upperDate("FOR VALUES FROM ('2026-01-01 00:00:00') TO ('2026-02-01 00:00:00')"), utc("2026-02-01"))
        XCTAssertEqual(PartitionRules.upperDate("FOR VALUES FROM ('2026-01-01 00:00:00+00') TO ('2026-02-01 00:00:00+00')"), utc("2026-02-01"))
        XCTAssertEqual(PartitionRules.upperDate("FOR VALUES FROM ('2026-01-01 00:00:00+04') TO ('2026-02-01 00:00:00+04')"), utc("2026-01-31 20:00:00"))
        XCTAssertEqual(PartitionRules.upperDate("FOR VALUES FROM ('2026-01-01 00:00:00+05:30') TO ('2026-02-01 00:00:00+05:30')"), utc("2026-01-31 18:30:00"))
    }
    func testBoundsThatCannotBeComparedWithTodayGiveNil() {
        for b in ["FOR VALUES FROM (1) TO (1000)", "FOR VALUES FROM ('2026-01-01') TO (MAXVALUE)", "FOR VALUES IN ('eu', 'us')", "FOR VALUES WITH (modulus 4, remainder 1)", "DEFAULT", "FOR VALUES FROM ('a') TO ('b')", "", "garbage"] {
            XCTAssertNil(PartitionRules.upperDate(b), b)
        }
    }

    private func part(_ name: String, _ bound: String) -> PGPartition { PGPartition(name: name, bound: bound, estimatedRows: 10, approxBytes: 8192) }
    private func table(_ parts: [PGPartition], key: String = "RANGE (created)", defaultRows: Bool? = nil) -> PGPartitionedTable { PGPartitionedTable(schema: "public", name: "ev", key: key, partitions: parts, defaultHasRows: defaultRows) }
    private let now = ISO8601DateFormatter().date(from: "2026-06-15T12:00:00Z")!
    private func bound(_ from: String, _ to: String) -> String { "FOR VALUES FROM ('\(from)') TO ('\(to)')" }

    func testPartitionsAheadAreFineAndTheLastOneRunningOutIsAWarning() {
        XCTAssertTrue(PartitionRules.findings([table([part("a", bound("2026-06-01", "2026-08-01"))])], now: now).isEmpty)
        let soon = PartitionRules.findings([table([part("a", bound("2026-06-01", "2026-06-20"))])], now: now)
        XCTAssertEqual(soon.first?.severity, .warning); XCTAssertTrue(soon[0].text.contains("ends in"), soon[0].text)
    }
    func testAnEndedLastPartitionIsCriticalWithoutADefaultAndAWarningWithOne() {
        let ended = [part("a", bound("2026-05-01", "2026-06-01"))]
        XCTAssertEqual(PartitionRules.findings([table(ended)], now: now).first?.severity, .critical)
        XCTAssertTrue(PartitionRules.findings([table(ended)], now: now)[0].text.contains("Inserts of current data fail"))
        let withDefault = PartitionRules.findings([table(ended + [part("d", "DEFAULT")])], now: now)
        XCTAssertEqual(withDefault.first?.severity, .warning); XCTAssertTrue(withDefault[0].text.contains("DEFAULT partition"))
    }
    func testRowsInTheDefaultPartitionAreReportedWhateverTheStrategy() {
        let f = PartitionRules.findings([table([part("eu", "FOR VALUES IN ('eu')"), part("d", "DEFAULT")], key: "LIST (region)", defaultRows: true)], now: now)
        XCTAssertEqual(f.count, 1); XCTAssertTrue(f[0].text.contains("rows in its DEFAULT partition"))
        XCTAssertTrue(PartitionRules.findings([table([part("d", "DEFAULT")], key: "LIST (region)", defaultRows: false)], now: now).isEmpty)
    }
    func testACatchAllPartitionToMaxvalueMeansTheTableCannotRunOut() {
        let t = table([part("old", bound("2026-05-01", "2026-06-01")), part("rest", "FOR VALUES FROM ('2026-06-01') TO (MAXVALUE)")])
        XCTAssertTrue(PartitionRules.isOpenEnded("FOR VALUES FROM ('2026-06-01') TO (MAXVALUE)")); XCTAssertFalse(PartitionRules.isOpenEnded(bound("2026-01-01", "2026-02-01")))
        XCTAssertTrue(PartitionRules.findings([t], now: now).isEmpty, "inserts of any date have a partition: no 'ran out' alarm")
        XCTAssertEqual(PartitionRules.findings([table([part("old", bound("2026-05-01", "2026-06-01"))])], now: now).first?.severity, .critical, "without the catch-all it is the real finding")
    }
    func testNonDateRangesAreOnlyCounted() {
        XCTAssertTrue(PartitionRules.findings([table([part("a", "FOR VALUES FROM (1) TO (1000)")], key: "RANGE (id)")], now: now).isEmpty)
        XCTAssertTrue(PartitionRules.findings([table([part("a", "FOR VALUES WITH (modulus 2, remainder 0)")], key: "HASH (id)")], now: now).isEmpty)
        XCTAssertEqual(table([], key: "range (x)").strategy, "RANGE")
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_PARTS"] != nil, let port = env["PARTS_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_PARTS / PARTS_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "parts"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    private let names = ["pt_ok", "pt_soon", "pt_ended", "pt_default", "pt_list", "pt_hash", "pt_num"]
    private func cleanUp() async { guard env["HOLD_PARTS"] != nil else { return }; for n in names { try? await exec("DROP TABLE IF EXISTS \(n) CASCADE") } }
    override func tearDown() async throws { await cleanUp() }

    /// F61: the same finding reaches the status dot (and so the alerts) through one cheap query.
    func testATableRunningOutOfPartitionsTurnsTheStatusDot() async throws {
        let d = try database(); await cleanUp()
        let clean = try await PostgresHealth.statusIssues(d, password: "x", limits: .standard)
        XCTAssertFalse(clean.contains { $0.text.contains("pt_") }, "nothing partitioned: nothing to say")
        try await exec("CREATE TABLE pt_soon (id int, created date) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_soon_a PARTITION OF pt_soon FOR VALUES FROM (current_date - 30) TO (current_date + 2)")
        try await exec("CREATE TABLE pt_ok (id int, created date) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_ok_a PARTITION OF pt_ok FOR VALUES FROM (current_date - 30) TO (current_date + 90)")
        try await exec("CREATE TABLE pt_list (id int, region text) PARTITION BY LIST (region)"); try await exec("CREATE TABLE pt_list_a PARTITION OF pt_list FOR VALUES IN ('eu')")
        let issues = try await PostgresHealth.statusIssues(d, password: "x", limits: .standard)
        XCTAssertTrue(issues.contains { $0.text.contains("public.pt_soon") && $0.text.contains("ends in") }, issues.map(\.text).joined(separator: "\n"))
        XCTAssertFalse(issues.contains { $0.text.contains("public.pt_ok") || $0.text.contains("pt_list") })
        let conn = try await PostgresDirect.withConnection(d, password: "x") { c in await PostgresDirect.partitionStatus(on: c) }
        XCTAssertEqual(Set(conn.filter { $0.name.hasPrefix("pt_") }.map(\.name)), ["pt_soon", "pt_ok"], "only range-partitioned tables are looked at")
    }

    func testRealPartitionedTablesAreFoundAndJudgedAgainstToday() async throws {
        _ = try database(); await cleanUp()
        // a range table with partitions ahead, one whose last partition ends in 3 days, one that ended last month, one with a DEFAULT partition holding a row
        try await exec("CREATE TABLE pt_ok (id int, created date) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_ok_a PARTITION OF pt_ok FOR VALUES FROM (current_date - 30) TO (current_date + 60)")
        try await exec("CREATE TABLE pt_soon (id int, created timestamptz) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_soon_a PARTITION OF pt_soon FOR VALUES FROM (current_date - 30) TO (current_date + 3)")
        try await exec("CREATE TABLE pt_ended (id int, created date) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_ended_a PARTITION OF pt_ended FOR VALUES FROM (current_date - 90) TO (current_date - 30)")
        try await exec("CREATE TABLE pt_default (id int, created date) PARTITION BY RANGE (created)")
        try await exec("CREATE TABLE pt_default_a PARTITION OF pt_default FOR VALUES FROM (current_date - 90) TO (current_date - 30)")
        try await exec("CREATE TABLE pt_default_d PARTITION OF pt_default DEFAULT"); try await exec("INSERT INTO pt_default VALUES (1, current_date)")
        try await exec("CREATE TABLE pt_list (id int, region text) PARTITION BY LIST (region)"); try await exec("CREATE TABLE pt_list_eu PARTITION OF pt_list FOR VALUES IN ('eu')")
        try await exec("CREATE TABLE pt_hash (id int) PARTITION BY HASH (id)"); try await exec("CREATE TABLE pt_hash_0 PARTITION OF pt_hash FOR VALUES WITH (modulus 2, remainder 0)"); try await exec("CREATE TABLE pt_hash_1 PARTITION OF pt_hash FOR VALUES WITH (modulus 2, remainder 1)")
        try await exec("CREATE TABLE pt_num (id int) PARTITION BY RANGE (id)"); try await exec("CREATE TABLE pt_num_a PARTITION OF pt_num FOR VALUES FROM (1) TO (1000)")

        let all = try await DirectBackend(db: try database(), password: "x").partitionedTables()
        let mine = all.filter { names.contains($0.name) }
        XCTAssertEqual(Set(mine.map(\.name)), Set(names), "only top-level tables, not their partitions")
        func t(_ n: String) -> PGPartitionedTable { mine.first { $0.name == n }! }
        XCTAssertEqual(t("pt_hash").partitions.count, 2); XCTAssertEqual(t("pt_hash").strategy, "HASH"); XCTAssertEqual(t("pt_list").strategy, "LIST")
        XCTAssertEqual(t("pt_default").defaultHasRows, true); XCTAssertNil(t("pt_ok").defaultHasRows)
        XCTAssertEqual(t("pt_ok").partitions.first?.name, "pt_ok_a")
        let found = PartitionRules.findings(mine)
        func text(_ n: String) -> String? { found.first { $0.text.hasPrefix("public.\(n)") }?.text }
        XCTAssertNil(text("pt_ok"), "partitions ahead: nothing to report"); XCTAssertNil(text("pt_list")); XCTAssertNil(text("pt_hash")); XCTAssertNil(text("pt_num"))
        XCTAssertTrue(text("pt_soon")?.contains("ends in") ?? false, text("pt_soon") ?? "none")
        XCTAssertTrue(text("pt_ended")?.contains("Inserts of current data fail") ?? false, text("pt_ended") ?? "none")
        XCTAssertTrue(found.contains { $0.text.hasPrefix("public.pt_default") && $0.text.contains("rows in its DEFAULT partition") })
        XCTAssertEqual(found.filter { $0.text.hasPrefix("public.pt_ended") }.first?.severity, .critical)
    }
}
