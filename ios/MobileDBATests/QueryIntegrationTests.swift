import XCTest
@testable import MobileDBA

/// F22 layers 2 and 3 against a real PostgreSQL (TEST_RUNNER_DIRECT_PG_*, TEST_RUNNER_HOLD_QUERY=1; the harness creates the tables).
/// Several tests deliberately go AROUND the statement check to prove the server itself refuses writes.
final class QueryIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func pg() throws -> (DirectDatabase, String) {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_QUERY"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_QUERY not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = env["DIRECT_PG_DB"]!
        db.username = env["DIRECT_PG_USER"]!; db.name = "pg"; db.allowQuery = true
        return (db, env["DIRECT_PG_PASSWORD"]!)
    }

    private func run(_ sql: String, rows: Int = 200, seconds: Int = 15, kind: QueryCheck.Kind? = nil) async throws -> QueryResult {
        let (db, pw) = try pg()
        let accepted: QueryCheck.Accepted
        switch QueryCheck.check(sql) {
        case let .success(a): accepted = a
        case let .failure(r): throw r
        }
        return try await PostgresDirect.runReadOnly(db, password: pw, accepted, limits: QueryLimits(rows: rows, seconds: seconds))
    }

    /// Goes around the check: sends exactly this text as a select, to see what the SERVER does with it.
    private func runUnchecked(_ sql: String) async throws -> QueryResult {
        let (db, pw) = try pg()
        return try await PostgresDirect.runReadOnly(db, password: pw, QueryCheck.Accepted(kind: .select, sql: sql), limits: QueryLimits())
    }

    private func scalar(_ sql: String) async throws -> String? {
        let (db, pw) = try pg()
        return try await PostgresDirect.withConnection(db, password: pw) { conn in
            try await PostgresDirect.rows(conn, "SELECT ((\(sql)))::text AS v").first.flatMap { try? $0["v"].decode(String?.self) } ?? nil
        }
    }

    private func assertScalar(_ sql: String, _ expected: String?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        let got = try await scalar(sql)
        XCTAssertEqual(got, expected, message, file: file, line: line)
    }

    // MARK: what comes back

    func testEveryColumnTypeComesBackAsReadableTextInColumnOrder() async throws {
        _ = try pg()
        let r = try await run("SELECT id, name, note, ts, n, j, arr, b, u, d, flag FROM q_sample ORDER BY id")
        XCTAssertEqual(r.columns, ["id", "name", "note", "ts", "n", "j", "arr", "b", "u", "d", "flag"], "the order of the select list")
        XCTAssertEqual(r.rows.count, 3)
        let a = r.rows[0]
        XCTAssertEqual(a[0], "1"); XCTAssertEqual(a[1], "Ada \"q\" Lovelace")
        XCTAssertNil(a[2], "NULL is nil, not the text null")
        XCTAssertEqual(a[3], "2024-03-05T10:20:30"); XCTAssertEqual(a[4], "12345.67")
        XCTAssertEqual(a[5], #"{"k": [1, 2], "s": "v"}"#, "json keeps its own text")
        XCTAssertEqual(a[6], "[1,2,3]")
        XCTAssertEqual(a[7], "\\xdeadbeef")
        XCTAssertEqual(a[8], "11111111-1111-1111-1111-111111111111"); XCTAssertEqual(a[9], "2024-03-05"); XCTAssertEqual(a[10], "true")
        XCTAssertEqual(r.rows[1][1], "Zoë 日本 😀 \t tab\nnewline")
        XCTAssertEqual(r.rows[2][1], "", "an empty string is not NULL")
        XCTAssertFalse(r.hasMore)
        XCTAssertGreaterThanOrEqual(r.milliseconds, 0)
    }

    func testTheRowCapFetchesOneMoreToSayThereIsMore() async throws {
        _ = try pg()
        var r = try await run("SELECT g FROM generate_series(1, 5000) g", rows: 200)
        XCTAssertEqual(r.rows.count, 200); XCTAssertTrue(r.hasMore); XCTAssertEqual(r.rows[0][0], "1"); XCTAssertEqual(r.rows[199][0], "200")
        r = try await run("SELECT g FROM generate_series(1, 5000) g", rows: 99_999)
        XCTAssertEqual(r.rows.count, 1_000, "the cap itself is capped"); XCTAssertTrue(r.hasMore)
        r = try await run("SELECT g FROM generate_series(1, 5) g", rows: 5)
        XCTAssertEqual(r.rows.count, 5); XCTAssertFalse(r.hasMore, "exactly the cap is not 'more'")
        r = try await run("SELECT g FROM generate_series(1, 6) g", rows: 5)
        XCTAssertEqual(r.rows.count, 5); XCTAssertTrue(r.hasMore)
    }

    func testAHugeTableIsNeverReadWholeIntoThePhone() async throws {
        _ = try pg()
        let started = Date()
        let r = try await run("SELECT * FROM q_big", rows: 50)       // 2 million rows
        XCTAssertEqual(r.rows.count, 50); XCTAssertTrue(r.hasMore)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "a cursor stops after the cap")
    }

    func testEmptyDuplicateAndUnnamedColumns() async throws {
        _ = try pg()
        var r = try await run("SELECT 1 WHERE false")
        XCTAssertEqual(r.rows.count, 0); XCTAssertFalse(r.hasMore)
        r = try await run("SELECT 1, 2, 'x'")
        XCTAssertEqual(r.columns, ["?column?", "?column?", "?column?"]); XCTAssertEqual(r.rows, [["1", "2", "x"]])
        r = try await run("SELECT id AS a, id AS a FROM q_sample ORDER BY id LIMIT 1")
        XCTAssertEqual(r.columns, ["a", "a"])
    }

    func testAHugeValueIsCutAndSaysSo() async throws {
        _ = try pg()
        let r = try await run("SELECT repeat('x', 50000) AS big")
        XCTAssertTrue(r.cellsCut); XCTAssertEqual(r.rows[0][0]?.count, QueryResult.cellLimit)
    }

    func testAComputedResultAndATrailingCommentRunFine() async throws {
        _ = try pg()
        let r = try await run("SELECT sum(g)::int AS total FROM generate_series(1, 100) g -- add them up")
        XCTAssertEqual(r.rows, [["5050"]])
        let w = try await run("WITH x AS (SELECT 2 AS a) SELECT a * 21 AS answer FROM x;")
        XCTAssertEqual(w.rows, [["42"]])
    }

    func testShowAndExplainReturnText() async throws {
        _ = try pg()
        let s = try await run("SHOW max_connections")
        XCTAssertEqual(s.columns, ["max_connections"]); XCTAssertEqual(s.rows.count, 1)
        let e = try await run("EXPLAIN SELECT * FROM q_sample WHERE id = 1")
        XCTAssertFalse(e.rows.isEmpty); XCTAssertTrue(e.rows[0][0]?.contains("q_sample") == true, "\(e.rows)")
        let j = try await run("EXPLAIN (FORMAT JSON) SELECT 1")
        XCTAssertTrue(j.rows[0][0]?.contains("Plan") == true, "\(j.rows)")
    }

    // MARK: layer 2: the server refuses writes even when the check is bypassed

    func testTheServerRefusesAWriteHiddenInAReadEvenWithoutTheCheck() async throws {
        _ = try pg()
        let before = try await scalar("SELECT count(*) FROM q_victim")
        do {
            _ = try await runUnchecked("WITH d AS (DELETE FROM q_victim RETURNING 1) SELECT * FROM d")
            XCTFail("the delete must not run")
        } catch {      // the wrapper alone already makes PostgreSQL refuse a write inside a WITH that is not at the top level
            XCTAssertTrue(error.localizedDescription.contains("top level") || error.localizedDescription.contains("only reads"), error.localizedDescription)
        }
        try await assertScalar("SELECT count(*) FROM q_victim", before, "nothing was deleted")
        for sql in ["WITH u AS (UPDATE q_victim SET v = 'x' RETURNING 1) SELECT * FROM u", "WITH i AS (INSERT INTO q_victim VALUES (99, 'new') RETURNING 1) SELECT * FROM i"] {
            do { _ = try await runUnchecked(sql); XCTFail("must not run: \(sql)") } catch {
                XCTAssertTrue(error.localizedDescription.contains("top level") || error.localizedDescription.contains("only reads"), error.localizedDescription)
            }
        }
        try await assertScalar("SELECT count(*) FROM q_victim", before)
        try await assertScalar("SELECT count(*) FROM q_victim WHERE v = 'x' OR id = 99", "0")
    }

    /// The realistic hole: a user-defined function that writes. The statement check cannot know, the read-only transaction can.
    func testAFunctionThatWritesIsStoppedByTheReadOnlyTransactionEvenThoughTheCheckAllowsIt() async throws {
        _ = try pg()
        guard case .success = QueryCheck.check("SELECT q_writer()") else { return XCTFail("the check cannot know what a function does: it passes") }
        let before = try await scalar("SELECT count(*) FROM q_victim")
        do { _ = try await run("SELECT q_writer()"); XCTFail("the insert must not run") }
        catch { XCTAssertTrue(error.localizedDescription.contains("only reads"), error.localizedDescription) }
        do { _ = try await run("SELECT q_cleaner()"); XCTFail("the delete must not run") }
        catch { XCTAssertTrue(error.localizedDescription.contains("only reads"), error.localizedDescription) }
        try await assertScalar("SELECT count(*) FROM q_victim", before, "nothing changed")
        try await assertScalar("SELECT count(*) FROM q_victim WHERE id = 77", "0")
    }

    func testTheServerRefusesASequenceMoveAndATableCreationEvenWithoutTheCheck() async throws {
        _ = try pg()
        let seqBefore = try await scalar("SELECT last_value FROM q_seq")
        do { _ = try await runUnchecked("SELECT nextval('q_seq')"); XCTFail("nextval must not run") }
        catch { XCTAssertTrue(error.localizedDescription.contains("only reads"), error.localizedDescription) }
        try await assertScalar("SELECT last_value FROM q_seq", seqBefore, "the sequence did not move")
        do { _ = try await runUnchecked("SELECT * INTO q_created FROM q_sample"); XCTFail("must not run") } catch {}
        try await assertScalar("SELECT to_regclass('q_created')::text", nil, "no table was created")
    }

    func testASecondStatementSmuggledThroughTheWrapperIsRejectedByTheProtocol() async throws {
        _ = try pg()
        let before = try await scalar("SELECT count(*) FROM q_victim")
        do { _ = try await runUnchecked("SELECT 1) q; DELETE FROM q_victim; --"); XCTFail("must not run") } catch {}
        try await assertScalar("SELECT count(*) FROM q_victim", before)
    }

    func testEveryRunEndsItsTransactionAndItsSession() async throws {
        _ = try pg()
        let base = try await scalar("SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()")
        _ = try await run("SELECT 1")
        _ = try? await runUnchecked("SELECT nextval('q_seq')")             // an error in the middle
        _ = try? await run("SELECT pg_sleep(3)", seconds: 1)                // a timeout in the middle
        try await Task.sleep(nanoseconds: 500_000_000)
        try await assertScalar("SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()", base, "no session is left behind")
        try await assertScalar("SELECT count(*) FROM pg_stat_activity WHERE state LIKE 'idle in transaction%'", "0")
    }

    // MARK: layer 3: limits

    func testALongQueryIsStoppedByTheTimeLimit() async throws {
        _ = try pg()
        let started = Date()
        do { _ = try await run("SELECT pg_sleep(10)", seconds: 1); XCTFail("must be stopped") }
        catch { XCTAssertTrue(error.localizedDescription.contains("1 seconds") && error.localizedDescription.contains("stopped"), error.localizedDescription) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testPermissionAndSyntaxErrorsReachThePersonInTheDatabasesWords() async throws {
        _ = try pg()
        do { _ = try await run("SELECT * FROM no_such_table"); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("no_such_table"), error.localizedDescription) }
        do { _ = try await run("SELECT FROM WHERE"); XCTFail() } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testTheBackendRefusesWhenTheDatabaseHasNotSwitchedItOn() async throws {
        _ = try pg()
        var (db, pw) = try pg()
        db.allowQuery = false
        let backend = DirectBackend(db: db, password: pw)
        do { _ = try await backend.runQuery(.init(kind: .select, sql: "SELECT 1"), limits: QueryLimits()); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("switched off"), error.localizedDescription) }
        db.allowQuery = true
        let ok = try await DirectBackend(db: db, password: pw).runQuery(.init(kind: .select, sql: "SELECT 1 AS one"), limits: QueryLimits())
        XCTAssertEqual(ok.rows, [["1"]])
    }
}
