import XCTest
@testable import MobileDBA

/// F22: layer 1, the statement check. Everything that must get through, and the many ways a write could be tried.
final class QueryCheckTests: XCTestCase {
    private func ok(_ sql: String, _ kind: QueryCheck.Kind? = nil, file: StaticString = #filePath, line: UInt = #line) {
        switch QueryCheck.check(sql) {
        case let .success(a): if let kind { XCTAssertEqual(a.kind, kind, sql, file: file, line: line) }
        case let .failure(r): XCTFail("should be allowed: \(sql)\n\(r.reason)", file: file, line: line)
        }
    }
    private func refused(_ sql: String, contains: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        switch QueryCheck.check(sql) {
        case .success: XCTFail("must be refused: \(sql)", file: file, line: line)
        case let .failure(r): if let contains { XCTAssertTrue(r.reason.lowercased().contains(contains.lowercased()), "\(sql)\n→ \(r.reason)", file: file, line: line) }
        }
    }

    func testPlainReadsAreAllowedAndClassified() {
        ok("SELECT 1", .select)
        ok("select * from pg_stat_activity where state = 'active'", .select)
        ok("WITH a AS (SELECT 1) SELECT * FROM a", .select)
        ok("VALUES (1), (2)", .select)
        ok("TABLE pg_database", .select)
        ok("SHOW max_connections", .show)
        ok("show all", .show)
        ok("EXPLAIN SELECT * FROM t", .explain)
        ok("EXPLAIN (VERBOSE, COSTS OFF, FORMAT JSON) SELECT 1", .explain)
        ok("  \n SELECT 1  ;  ", .select)
        ok("SELECT 1;;;", .select)
        ok("SELECT count(*) FROM t -- how many", .select)
        ok("/* note */ SELECT 1", .select)
    }

    func testTheTrailingSemicolonIsRemovedFromWhatIsSent() throws {
        guard case let .success(a) = QueryCheck.check("SELECT 1 ;\n") else { return XCTFail() }
        XCTAssertEqual(a.sql, "SELECT 1")
    }

    func testEmptyAndOnlyComments() {
        refused("", contains: "first")
        refused("   \n ", contains: "first")
        refused("-- nothing here", contains: "first")
        refused("/* nothing */", contains: "first")
        refused(";", contains: "first")
    }

    func testOnlyReadStatementsMayStart() {
        for s in ["INSERT INTO t VALUES (1)", "UPDATE t SET a = 1", "DELETE FROM t", "DROP TABLE t", "CREATE TABLE t (a int)", "ALTER TABLE t ADD b int",
                  "TRUNCATE t", "GRANT ALL ON t TO u", "COPY t TO '/tmp/x'", "CALL p()", "DO $$ BEGIN END $$", "VACUUM", "SET ROLE x", "RESET ALL",
                  "BEGIN", "COMMIT", "ROLLBACK", "LOCK TABLE t", "LISTEN x", "NOTIFY x", "REINDEX TABLE t", "CLUSTER t", "REFRESH MATERIALIZED VIEW m",
                  "EXECUTE p", "PREPARE p AS SELECT 1", "ANALYZE t", "DECLARE c CURSOR FOR SELECT 1", "MERGE INTO t USING s ON true WHEN MATCHED THEN DELETE"] {
            refused(s, contains: "only reading")
        }
    }

    func testMoreThanOneStatementIsRefused() {
        refused("SELECT 1; SELECT 2", contains: "one statement")
        refused("SELECT 1; DROP TABLE t", contains: "one statement")
        refused("SELECT 1;\n-- fine\nDELETE FROM t", contains: "one statement")
        refused("SELECT 1; /* c */ SELECT 2")
        ok("SELECT 'a;b'")            // a semicolon inside a string is just text
        ok("SELECT \"a;b\" FROM t")
        ok("SELECT 1 /* ; DROP TABLE t */")
        ok("SELECT 1 -- ; DROP TABLE t")
    }

    func testDataModifyingStatementsHiddenInsideAReadAreRefused() {
        refused("WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", contains: "DELETE")
        refused("WITH i AS (INSERT INTO t VALUES (1) RETURNING *) SELECT * FROM i", contains: "INSERT")
        refused("WITH u AS (UPDATE t SET a = 1 RETURNING *) SELECT * FROM u", contains: "UPDATE")
        refused("WITH m AS (MERGE INTO t USING s ON true WHEN MATCHED THEN DELETE RETURNING *) SELECT * FROM m", contains: "MERGE")
        refused("select * into newtable from t", contains: "INTO")
        refused("SELECT * FROM t FOR UPDATE", contains: "UPDATE")
        refused("SELECT * FROM t FOR SHARE", contains: "FOR SHARE")
        refused("SELECT * FROM t FOR NO KEY UPDATE")
        refused("SELECT * FROM t FOR KEY SHARE", contains: "FOR KEY")
        refused("select * from t for\n  update")
        refused("WITH x AS (SELECT 1) /* sneaky */ DELETE FROM t")
    }

    func testExplainNeverRunsTheStatement() {
        refused("EXPLAIN ANALYZE SELECT 1", contains: "runs the statement")
        refused("EXPLAIN (ANALYZE) SELECT 1", contains: "runs the statement")
        refused("EXPLAIN (ANALYSE, BUFFERS) SELECT 1")
        refused("explain analyze verbose select 1")
        refused("EXPLAIN DELETE FROM t")
        refused("EXPLAIN (COSTS OFF) UPDATE t SET a = 1")
    }

    func testWordsInsideStringsCommentsAndQuotedNamesAreNotMistakenForStatements() {
        ok("SELECT 'delete from t; drop table x'")
        ok("SELECT 'it''s an update; insert into x'")
        ok("SELECT E'it\\'s a DELETE'")
        ok("SELECT $$ DELETE FROM t; $$")
        ok("SELECT $tag$ INSERT INTO t $tag$ AS a")
        ok("SELECT \"update\", \"delete\" FROM t")
        ok("SELECT 1 /* UPDATE t SET a = 1 */")
        ok("SELECT 1 -- DELETE FROM t")
        ok("SELECT /* outer /* nested */ still a comment DELETE */ 1")
        ok("SELECT $1")
    }

    func testStringEscapesAreReadTheWayPostgreSQLReadsThem() {
        // in E'...' a backslash escapes the quote, so this is ONE string literal (PostgreSQL reads it the same way): harmless
        ok("SELECT E'a\\' ; DELETE FROM t ; --'")
        // in a plain string a backslash is just a character, so the string ends at the second quote and what follows is a second statement
        refused("SELECT 'a\\' ; DELETE FROM t ; --'", contains: "one statement")
        refused("SELECT E'x'; DELETE FROM t", contains: "one statement")
        refused("SELECT E'a\\'' ; DELETE FROM t")      // an escaped quote followed by a real doubled quote still has to end somewhere
    }

    func testUnclosedThingsAreRefusedNotGuessed() {
        refused("SELECT 'abc", contains: "string")
        refused("SELECT \"abc", contains: "quoted")
        refused("SELECT 1 /* never closed", contains: "comment")
        refused("SELECT $$ never closed", contains: "$$")
    }

    func testFunctionsThatActOutsideTheTransactionAreRefused() {
        for f in ["pg_terminate_backend(123)", "pg_cancel_backend(123)", "pg_reload_conf()", "pg_rotate_logfile()", "pg_switch_wal()", "pg_create_restore_point('x')",
                  "pg_drop_replication_slot('s')", "pg_promote()", "pg_advisory_lock(1)", "pg_try_advisory_lock(1)", "pg_notify('c','m')", "set_config('a','b',false)",
                  "nextval('s')", "setval('s', 1)", "lo_import('/etc/passwd')", "lo_unlink(1)", "dblink('x','y')", "pg_read_file('/etc/passwd')",
                  "pg_read_binary_file('x')", "pg_stat_reset()", "pg_logical_emit_message(true,'a','b')"] {
            refused("SELECT \(f)", contains: "not allowed")
        }
    }

    func testTheSameFunctionsAreCaughtWhenQualifiedQuotedOrUppercase() {
        refused("SELECT pg_catalog.pg_terminate_backend(1)")
        refused("SELECT \"pg_terminate_backend\"(1)")
        refused("SELECT pg_catalog.\"pg_terminate_backend\"(1)")
        refused("SELECT PG_TERMINATE_BACKEND(1)")
        refused("SELECT pg_terminate_backend (1)")
        refused("SELECT * FROM pg_stat_activity WHERE pg_cancel_backend(pid)")
        refused("SELECT 1 WHERE EXISTS (SELECT pg_terminate_backend(pid) FROM pg_stat_activity)")
        refused("SELECT * FROM t WHERE nextval('s') > 0")
    }

    func testHarmlessLookalikesAreAllowed() {
        ok("SELECT pg_backend_pid()")
        ok("SELECT pg_size_pretty(pg_database_size(current_database()))")
        ok("SELECT * FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 10")
        ok("SELECT pg_is_in_recovery()")
        ok("SELECT current_setting('max_connections')")
        ok("SELECT count(*) FROM pg_locks")
        ok("SELECT * FROM t FETCH FIRST 5 ROWS ONLY")
        ok("SELECT x AS \"comment\" FROM t")
        ok("SELECT comment FROM t")            // not a statement word where it would matter
        ok("SELECT lower('A'), lpad('1', 3, '0'), lowest FROM t")
    }

    func testOverlongQueriesAreRefused() {
        refused("SELECT '" + String(repeating: "a", count: QueryCheck.maxLength) + "'", contains: "longer")
        ok("SELECT '" + String(repeating: "a", count: 5_000) + "'")
    }

    func testTheRefusalSaysWhatToDo() {
        guard case let .failure(r) = QueryCheck.check("SELECT * FROM t WHERE update = 1") else { return XCTFail() }
        XCTAssertTrue(r.reason.contains("double quotes"), r.reason)
    }

    // MARK: layer 2 and 3: what is sent

    func testTheStatementsStartReadOnlyEndWithARollbackAndCarryTheLimits() {
        let a = QueryCheck.Accepted(kind: .select, sql: "SELECT 1")
        let s = QueryRun.statements(a, QueryLimits(rows: 200, seconds: 15))
        XCTAssertEqual(s.first, "BEGIN READ ONLY")
        XCTAssertEqual(s.last, "ROLLBACK")
        XCTAssertTrue(s.contains("SET LOCAL statement_timeout = '15000ms'"))
        XCTAssertTrue(s.contains("SET LOCAL lock_timeout = '3000ms'"))
        XCTAssertTrue(s.contains { $0.hasPrefix("DECLARE mdba_query NO SCROLL CURSOR FOR SELECT row_to_json(q)::text AS r FROM (") && $0.contains("SELECT 1") })
        XCTAssertTrue(s.contains("FETCH FORWARD 201 FROM mdba_query"), "one row more than the cap, to know there is more")
        XCTAssertFalse(s.joined().lowercased().contains("commit"))
    }

    func testShowAndExplainRunDirectlyInsideTheSameReadOnlyTransaction() {
        let s = QueryRun.statements(.init(kind: .show, sql: "SHOW max_connections"), QueryLimits())
        XCTAssertEqual(s, ["BEGIN READ ONLY", "SET LOCAL statement_timeout = '15000ms'", "SET LOCAL lock_timeout = '3000ms'", "SHOW max_connections", "ROLLBACK"])
    }

    func testLimitsAreClamped() {
        XCTAssertEqual(QueryLimits(rows: 99_999, seconds: 9_999).clamped, QueryLimits(rows: 1_000, seconds: 60))
        XCTAssertEqual(QueryLimits(rows: 0, seconds: -5).clamped, QueryLimits(rows: 1, seconds: 1))
        let s = QueryRun.statements(.init(kind: .select, sql: "SELECT 1"), QueryLimits(rows: 99_999, seconds: 9_999))
        XCTAssertTrue(s.contains("FETCH FORWARD 1001 FROM mdba_query")); XCTAssertTrue(s.contains("SET LOCAL statement_timeout = '60000ms'"))
    }

    func testTheUserSqlCannotCloseTheWrapperAndAddAStatement() {
        // the checker refuses a second statement; and what is sent is ONE DECLARE: the user's text only ever sits inside the parentheses
        refused("SELECT 1) q; DELETE FROM t; --")
        refused("SELECT 1) q UNION SELECT 2; DROP TABLE t")
    }

    func testDatabaseErrorsAreExplained() {
        let l = QueryLimits(rows: 10, seconds: 20)
        XCTAssertTrue(QueryRun.friendly("canceling statement due to statement timeout", l).contains("20 seconds"))
        XCTAssertTrue(QueryRun.friendly("cannot execute DELETE in a read-only transaction", l).contains("Nothing was changed"))
        XCTAssertEqual(QueryRun.friendly("permission denied for table t", l), "permission denied for table t")
    }

    // MARK: reading a row

    func testRowsComeBackInColumnOrderWithNullsAndNestedValues() throws {
        let p = try XCTUnwrap(OrderedJSON.parseObject(#"{"id":1,"name":"a \"q\" b","z":null,"ok":true,"n":-2.50e3,"tags":["x","y,z"],"o":{"k":"v}"},"é":"é\n"}"#))
        XCTAssertEqual(p.map(\.key), ["id", "name", "z", "ok", "n", "tags", "o", "é"], "the order the columns were written, not alphabetical")
        XCTAssertEqual(p[0].value, "1"); XCTAssertEqual(p[1].value, "a \"q\" b"); XCTAssertNil(p[2].value)
        XCTAssertEqual(p[3].value, "true"); XCTAssertEqual(p[4].value, "-2.50e3")
        XCTAssertEqual(p[5].value, #"["x","y,z"]"#); XCTAssertEqual(p[6].value, #"{"k":"v}"}"#); XCTAssertEqual(p[7].value, "é\n")
        XCTAssertEqual(OrderedJSON.parseObject("{}")?.count, 0)
        XCTAssertEqual(OrderedJSON.parseObject(#"{"a":1,"a":2}"#)?.map(\.key), ["a", "a"], "duplicate column names stay")
        XCTAssertNil(OrderedJSON.parseObject("not json")); XCTAssertNil(OrderedJSON.parseObject(#"{"a":1"#)); XCTAssertNil(OrderedJSON.parseObject("[1]"))
    }

    // MARK: settings and snippets

    func testTheRunnerIsOffUntilSwitchedOnAndOnlyOnPostgreSQL() throws {
        var d = DirectDatabase(); d.kind = .postgres
        XCTAssertFalse(d.asTarget.allowQuery, "off by default")
        d.allowQuery = true
        XCTAssertTrue(d.asTarget.allowQuery)
        d.kind = .oracle
        XCTAssertFalse(d.asTarget.allowQuery, "Oracle is not in v1, even if the flag were set")
        let old = #"{"id":"11111111-1111-1111-1111-111111111111","name":"n","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}"#
        XCTAssertFalse(try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8)).allowQuery, "databases saved before F22 load with it off")
    }

    func testSnippetsAreNamedReplacedAndCapped() {
        var r = QuerySnippetRules.saving(name: "  slow   ones ", sql: "SELECT 1", into: [])
        XCTAssertNil(r.problem); XCTAssertEqual(r.list.first?.name, "slow ones")
        r = QuerySnippetRules.saving(name: "SLOW ONES", sql: "SELECT 2", into: r.list)
        XCTAssertEqual(r.list.count, 1, "the same name (any case) replaces"); XCTAssertEqual(r.list[0].sql, "SELECT 2")
        XCTAssertNotNil(QuerySnippetRules.saving(name: "", sql: "SELECT 1", into: []).problem)
        XCTAssertNotNil(QuerySnippetRules.saving(name: "x", sql: "  ", into: []).problem)
        var many: [QuerySnippet] = []
        for i in 0 ..< QuerySnippetRules.maxSnippets { many = QuerySnippetRules.saving(name: "s\(i)", sql: "SELECT \(i)", into: many).list }
        XCTAssertEqual(many.count, 50)
        XCTAssertNotNil(QuerySnippetRules.saving(name: "one more", sql: "SELECT 1", into: many).problem)
        XCTAssertEqual(QuerySnippetRules.saving(name: String(repeating: "n", count: 200), sql: "SELECT 1", into: []).list[0].name.count, 60)
    }

    @MainActor func testSnippetsKeepOnlyTextAndStayOutOfBackups() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("snippets.json")
        let s = QuerySnippets(url: url)
        XCTAssertNil(s.save(name: "locks", sql: "SELECT * FROM pg_locks"))
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(QuerySnippets(url: url).items.map(\.name), ["locks"])
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        s.delete(s.items[0].id)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(QuerySnippets(url: url).items.isEmpty)
    }
}
