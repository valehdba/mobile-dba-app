import XCTest
@testable import MobileDBA

final class SessionSearchTests: XCTestCase {
    private func s(_ id: String, user: String? = nil, db: String? = nil, app: String? = nil, client: String? = nil, state: String? = nil,
                   wait: String? = nil, seconds: Double? = nil, sql: String? = nil, blocking: [String] = [], blockedBy: [String] = []) -> DBSession {
        DBSession(id: id, user: user, database: db, application: app, client: client, state: state, waitEvent: wait, durationSeconds: seconds,
                  query: sql, blockedBy: blockedBy, blocking: blocking)
    }

    private var sample: [DBSession] {
        [
            s("101", user: "app_orders", db: "orders", app: "orders-api", client: "10.0.0.5", state: "active", wait: "Lock:advisory", seconds: 300, sql: "SELECT * FROM orders WHERE id = 1", blocking: ["102", "103"]),
            s("102", user: "nightly_etl", db: "orders", app: "etl", client: "10.0.0.9", state: "active", wait: "Lock:advisory", seconds: 280, sql: "UPDATE orders SET paid = true", blockedBy: ["101"]),
            s("103", user: "report_ro", db: "dwh", app: "metabase", client: "10.0.0.7", state: "idle", seconds: 50, sql: "SELECT count(*) FROM sales"),
            s("104", user: "postgres", db: "postgres", app: "psql", client: "127.0.0.1", state: "idle in transaction", seconds: 900, sql: "SELECT pg_sleep(600)"),
            s("105", user: nil, db: nil, state: nil, seconds: nil),
        ]
    }

    // MARK: parsing

    func testParsesWordsPrefixesQuotesAndExclusions() {
        let q = SessionQuery.parse(#"user:app_orders "select count" -pg_sleep -db:dwh plain"#)
        XCTAssertEqual(q.terms, [
            .init(field: .user, text: "app_orders", excluded: false),
            .init(field: nil, text: "select count", excluded: false),
            .init(field: nil, text: "pg_sleep", excluded: true),
            .init(field: .database, text: "dwh", excluded: true),
            .init(field: nil, text: "plain", excluded: false),
        ])
    }

    func testEmptyAndBlankInputsAreEmptyQueries() {
        for text in ["", "   ", "\t\n", "-", " - ", "\"\"", "user:"] { XCTAssertTrue(SessionQuery.parse(text).isEmpty, "'\(text)'") }
    }

    func testAnUnknownPrefixIsPlainText() {
        XCTAssertEqual(SessionQuery.parse("http://x").terms, [.init(field: nil, text: "http://x", excluded: false)])
        XCTAssertEqual(SessionQuery.parse("foo:bar").terms, [.init(field: nil, text: "foo:bar", excluded: false)])
    }

    func testPrefixAliases() {
        for (prefix, field) in [("db", SessionField.database), ("database", .database), ("app", .application), ("program", .application), ("host", .client),
                                ("status", .state), ("event", .wait), ("query", .sql), ("pid", .id), ("sid", .id), ("USER", .user)] {
            XCTAssertEqual(SessionQuery.parse("\(prefix):x").terms.first?.field, field, prefix)
        }
    }

    func testCurlyQuotesFromTheKeyboardQuoteAPhraseToo() {
        XCTAssertEqual(SessionQuery.parse("sql:“select count” user:x").terms,
                       [.init(field: .sql, text: "select count", excluded: false), .init(field: .user, text: "x", excluded: false)])
        XCTAssertEqual(SessionQuery.parse("-„pg sleep“").terms, [.init(field: nil, text: "pg sleep", excluded: true)])
        XCTAssertEqual(SessionQuery.parse("«a b»").terms.first?.text, "a b")
    }

    func testAMissingClosingQuoteJustEndsThePhrase() {
        XCTAssertEqual(SessionQuery.parse(#"sql:"select co"#).terms, [.init(field: .sql, text: "select co", excluded: false)])
    }

    func testAHyphenInsideAWordIsNotAnExclusion() {
        XCTAssertEqual(SessionQuery.parse("orders-api").terms, [.init(field: nil, text: "orders-api", excluded: false)])
    }

    // MARK: matching

    func testWordsMatchAnywhereCaseInsensitively() {
        func ids(_ text: String) -> [String] { SessionQuery.parse(text).apply(sample).map(\.id) }
        XCTAssertEqual(ids("ORDERS"), ["101", "102"], "user, database, program and SQL are all searched")
        XCTAssertEqual(ids("metabase"), ["103"])
        XCTAssertEqual(ids("10.0.0"), ["101", "102", "103"])
        XCTAssertEqual(ids("lock"), ["101", "102"], "the wait event is searched")
        XCTAssertEqual(ids("zzz"), [])
        XCTAssertEqual(ids(""), ["101", "102", "103", "104", "105"])
    }

    func testAllWordsMustMatch() {
        XCTAssertEqual(SessionQuery.parse("orders update").apply(sample).map(\.id), ["102"])
        XCTAssertEqual(SessionQuery.parse("orders select").apply(sample).map(\.id), ["101"])
    }

    func testAPrefixLimitsTheWordToOneField() {
        XCTAssertEqual(SessionQuery.parse("user:orders").apply(sample).map(\.id), ["101"], "only the user, not the database or the SQL")
        XCTAssertEqual(SessionQuery.parse("db:orders").apply(sample).map(\.id), ["101", "102"])
        XCTAssertEqual(SessionQuery.parse("state:idle").apply(sample).map(\.id), ["103", "104"], "idle and idle in transaction both contain idle")
        XCTAssertEqual(SessionQuery.parse("id:104").apply(sample).map(\.id), ["104"])
    }

    func testExclusions() {
        XCTAssertEqual(SessionQuery.parse("-pg_sleep").apply(sample).map(\.id), ["101", "102", "103", "105"])
        XCTAssertEqual(SessionQuery.parse("orders -user:nightly_etl").apply(sample).map(\.id), ["101"])
        XCTAssertEqual(SessionQuery.parse("-zzz").apply(sample).count, 5, "excluding something absent excludes nothing")
    }

    func testQuotedPhrasesKeepTheirSpaces() {
        XCTAssertEqual(SessionQuery.parse(#""count(*) from""#).apply(sample).map(\.id), ["103"])
        XCTAssertEqual(SessionQuery.parse(#""from sales select""#).apply(sample).count, 0, "the phrase is not split into words")
    }

    func testTextIsMatchedLiterally() {
        let list = [s("1", sql: "SELECT 100% (a+b) [x] FROM t WHERE c = 'it''s'"), s("2", sql: "select anything")]
        for (text, expected) in [("100%", ["1"]), ("(a+b)", ["1"]), ("[x]", ["1"]), (".*", []), ("a|b", []), ("^select", []), ("'it''s'", ["1"]), ("\\", [])] {
            XCTAssertEqual(SessionQuery.parse(text).apply(list).map(\.id), expected, text)
        }
    }

    func testDiacriticsAreIgnored() {
        XCTAssertEqual(SessionQuery.parse("musteri").apply([s("1", sql: "SELECT * FROM müşteri")]).count, 1)
        XCTAssertEqual(SessionQuery.parse("müşteri").apply([s("1", sql: "SELECT * FROM musteri")]).count, 1)
        XCTAssertEqual(SessionQuery.parse("MÜŞTERI").apply([s("1", sql: "select * from müşteri")]).count, 1)
    }

    func testOracleShapedSessions() {
        let list = [s("58,13382", user: "MDBA", db: nil, app: "sqlplus@host (TNS V1-V3)", state: "inactive", seconds: 12), s("223,37404", user: "APP", state: "active", seconds: 5)]
        XCTAssertEqual(SessionQuery.parse("mdba").apply(list).map(\.id), ["58,13382"], "Oracle user names are upper case")
        XCTAssertEqual(SessionQuery.parse("id:223,").apply(list).map(\.id), ["223,37404"], "a sid,serial# id can be typed in part")
        XCTAssertEqual(SessionQuery.parse("sqlplus").apply(list).count, 1)
        XCTAssertEqual(SessionQuery.parse("db:orders").apply(list).count, 0, "a field a session lacks never matches")
    }

    func testSessionsWithMissingFieldsAreSafe() {
        XCTAssertEqual(SessionQuery.parse("user:x").apply([s("105")]).count, 0)
        XCTAssertEqual(SessionQuery.parse("-user:x").apply([s("105")]).count, 1)
    }

    func testMatchedFieldsSayWhereTheWordsWere() {
        let q = SessionQuery.parse("orders select")
        XCTAssertEqual(q.matchedFields(in: sample[0]), [.user, .database, .application, .sql])
        XCTAssertEqual(SessionQuery.parse("-pg_sleep").matchedFields(in: sample[0]), [], "an exclusion is not a match")
        XCTAssertEqual(SessionQuery.parse("lock").matchedFields(in: sample[0]), [.wait])
    }

    // MARK: sorting

    private func ids(_ sort: SessionSort, _ list: [DBSession]? = nil) -> [String] { sort.sorted(list ?? sample).map(\.id) }

    func testSortByDuration() {
        XCTAssertEqual(ids(.longest), ["104", "101", "102", "103", "105"], "a session with no duration sorts last")
        XCTAssertEqual(ids(.shortest), ["103", "102", "101", "104", "105"], "and last again, not first")
    }

    func testSortByUserAndDatabaseCaseInsensitiveWithMissingLast() {
        XCTAssertEqual(ids(.user), ["101", "102", "104", "103", "105"])   // app_orders, nightly_etl, postgres, report_ro, (none)
        XCTAssertEqual(ids(.database), ["103", "101", "102", "104", "105"], "stable: 101 before 102 (both orders)")
        let mixed = [s("1", user: "bravo"), s("2", user: "Alpha"), s("3", user: "alpha")]
        XCTAssertEqual(ids(.user, mixed), ["2", "3", "1"], "Alpha and alpha are equal here, so they keep their order")
    }

    func testSortByStateUsesRiskOrderThenLongestFirst() {
        let list = [s("1", state: "idle", seconds: 10), s("2", state: "active", seconds: 5), s("3", state: "idle in transaction", seconds: 1),
                    s("4", state: "active", seconds: 50), s("5", state: "killed"), s("6", state: "inactive", seconds: 99)]
        XCTAssertEqual(ids(.state, list), ["4", "2", "3", "6", "1", "5"])
    }

    func testSortByBlockingPutsTheBiggestBlockerFirst() {
        XCTAssertEqual(ids(.blocking).first, "101")
        let list = [s("1", seconds: 10, blocking: ["9"]), s("2", seconds: 5, blocking: ["8"]), s("3", seconds: 1, blocking: ["7", "6"]), s("4", seconds: 99)]
        XCTAssertEqual(ids(.blocking, list), ["3", "1", "2", "4"], "most blocked, then longest")
    }

    func testSortByIdIsNumeric() {
        XCTAssertEqual(ids(.id, [s("100"), s("20"), s("3")]), ["3", "20", "100"])
        XCTAssertEqual(ids(.id, [s("223,5"), s("58,9"), s("9,1")]), ["9,1", "58,9", "223,5"], "Oracle ids order by sid")
    }

    func testDefaultKeepsTheOrderTheyArrivedIn() {
        XCTAssertEqual(ids(.natural), sample.map(\.id))
    }

    func testSortingIsStableAndLosesNothing() {
        for sort in SessionSort.allCases {
            let out = sort.sorted(sample)
            XCTAssertEqual(Set(out.map(\.id)), Set(sample.map(\.id)), sort.label)
            XCTAssertEqual(out.count, sample.count, sort.label)
        }
        let ties = (1 ... 6).map { s("\($0)", user: "same", seconds: 10) }
        XCTAssertEqual(ids(.user, ties), ties.map(\.id))
        XCTAssertEqual(ids(.longest, ties), ties.map(\.id))
    }

    func testEmptyAndSingleLists() {
        for sort in SessionSort.allCases { XCTAssertEqual(sort.sorted([]).count, 0); XCTAssertEqual(sort.sorted([sample[0]]).count, 1) }
    }

    // MARK: the pipeline

    func testStateFilterThenSearchThenSort() {
        let out = SessionView.shown(sample, state: .active, query: .parse("orders"), sort: .shortest)
        XCTAssertEqual(out.map(\.id), ["102", "101"])
        XCTAssertEqual(SessionView.shown(sample, state: .idleInTransaction, query: .parse("orders"), sort: .natural).count, 0)
        XCTAssertEqual(SessionView.shown(sample, state: .all, query: .parse(""), sort: .natural).count, 5)
    }
}
