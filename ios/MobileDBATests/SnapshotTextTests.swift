import XCTest
@testable import MobileDBA

final class SnapshotTextTests: XCTestCase {
    private func session(_ id: String, user: String? = "alice", db: String? = "orders", app: String? = "psql", state: String? = "active", secs: Double? = 65,
                         wait: String? = nil, query: String? = "SELECT *\n   FROM t WHERE card = '4111'", blockedBy: [String] = [], blocking: [String] = []) -> DBSession {
        DBSession(id: id, user: user, database: db, application: app, client: nil, state: state, waitEvent: wait, durationSeconds: secs, query: query, blockedBy: blockedBy, blocking: blocking)
    }
    private var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    func testHeaderHasNameEngineTimeAndPluralCount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let h = SnapshotText.header(name: "Orders PG", kind: .postgres, what: "all sessions", count: 2, now: now, calendar: cal)
        XCTAssertEqual(h, "Orders PG · PostgreSQL · all sessions · 2027-01-15 08:00:00\n2 sessions")
        XCTAssertTrue(SnapshotText.header(name: "x", kind: .oracle, what: "w", count: 1, now: now, calendar: cal).hasSuffix("\n1 session"))
    }

    func testSQLIsLeftOutByDefaultBecauseItCanHoldData() {
        let l = SnapshotText.line(session("12"), includeSQL: false)
        XCTAssertFalse(l.contains("4111"))
        XCTAssertFalse(l.contains("SQL:"))
        XCTAssertEqual(l, "#12 alice@orders app=psql active 1m 5s")
    }

    func testSQLWhenAskedForIsOneLineAndCut() {
        let l = SnapshotText.line(session("12"), includeSQL: true)
        XCTAssertTrue(l.contains("\n  SQL: SELECT * FROM t WHERE card = '4111'"), l)
        let long = SnapshotText.line(session("1", query: String(repeating: "x", count: 500)), includeSQL: true, sqlLimit: 50)
        XCTAssertTrue(long.hasSuffix(String(repeating: "x", count: 50) + "…"))
    }

    func testBlockingAndWaitsAreSpelledOut() {
        let l = SnapshotText.line(session("7", wait: "Lock/relation", blockedBy: ["3", "4"], blocking: ["9"]), includeSQL: false)
        XCTAssertTrue(l.contains("waiting: Lock/relation"))
        XCTAssertTrue(l.contains("blocked by #3, #4"))
        XCTAssertTrue(l.contains("blocking 1"))
    }

    func testMissingFieldsDoNotBreakTheLine() {
        let l = SnapshotText.line(session("5", user: nil, db: nil, app: nil, state: nil, secs: nil, query: nil), includeSQL: true)
        XCTAssertEqual(l, "#5 ? -")
    }

    func testLockTreeIsIndentedAndSummarised() {
        let leaf = LockNode(session: session("3", blockedBy: ["1"]), children: [], descendants: 0, maxWaitSeconds: 0, cycle: false)
        let mid = LockNode(session: session("2", blockedBy: ["1"], blocking: ["3"]), children: [leaf], descendants: 1, maxWaitSeconds: 30, cycle: false)
        let root = LockNode(session: session("1", blocking: ["2"]), children: [mid], descendants: 2, maxWaitSeconds: 125, cycle: false)
        let text = SnapshotText.lockTree([root], name: "db", kind: .postgres, includeSQL: false, now: Date(timeIntervalSince1970: 0))
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[2].hasPrefix("#1 ") && lines[2].contains("holds up 2, longest wait 2m 5s"), lines[2])
        XCTAssertTrue(lines[3].hasPrefix("└ #2"), lines[3])
        XCTAssertTrue(lines[4].hasPrefix("  └ #3"), lines[4])
        XCTAssertTrue(SnapshotText.lockTree([], name: "db", kind: .oracle, includeSQL: false).contains("0 sessions"))
    }
}
