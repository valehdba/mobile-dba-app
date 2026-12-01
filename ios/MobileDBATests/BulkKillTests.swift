import XCTest
@testable import MobileDBA

final class BulkKillTests: XCTestCase {
    private func s(_ id: String, _ state: String, age: Double?, user: String? = "app", blocking: [String] = []) -> DBSession {
        DBSession(id: id, user: user, database: "db", application: nil, client: nil, state: state, waitEvent: nil, durationSeconds: age, query: nil, blockedBy: [], blocking: blocking)
    }
    private func crit(_ rule: BulkRule = .idleInTransaction, minutes: Int = 30, user: String = "", cap: Int = 10, kind: DBKind = .postgres) -> BulkCriteria {
        var c = BulkCriteria(); c.rule = rule; c.minMinutes = minutes; c.user = user; c.cap = cap; c.kind = kind; return c
    }

    func testRuleMatchesStateAndAge() {
        let c = crit()
        XCTAssertTrue(c.matches(s("1", "idle in transaction", age: 1800)))
        XCTAssertTrue(c.matches(s("2", "idle in transaction (aborted)", age: 9999)))
        XCTAssertFalse(c.matches(s("3", "idle in transaction", age: 1799)), "just under the age")
        XCTAssertFalse(c.matches(s("4", "idle", age: 9999)))
        XCTAssertFalse(c.matches(s("5", "active", age: 9999)))
        XCTAssertFalse(c.matches(s("6", "idle in transaction", age: nil)), "unknown age is never matched")
    }

    func testIdleAndActiveRulesAndModes() {
        XCTAssertTrue(crit(.idle, minutes: 1).matches(s("1", "idle", age: 60)))
        XCTAssertTrue(crit(.idle, minutes: 1, kind: .oracle).matches(s("1", "inactive", age: 60)))
        XCTAssertTrue(crit(.longActive, minutes: 1).matches(s("1", "active", age: 61)))
        XCTAssertEqual(BulkRule.longActive.mode, .cancel)
        XCTAssertEqual(BulkRule.idle.mode, .terminate)
        XCTAssertFalse(BulkRule.choices(for: .oracle).contains(.idleInTransaction))
    }

    func testUserFilterIsCaseInsensitive() {
        let c = crit(.idle, minutes: 1, user: " APP ")
        XCTAssertTrue(c.matches(s("1", "idle", age: 120, user: "app")))
        XCTAssertFalse(c.matches(s("2", "idle", age: 120, user: "other")))
        XCTAssertFalse(c.matches(s("3", "idle", age: 120, user: nil)))
    }

    func testPlanIsOldestFirstCappedAndHasExactSQL() throws {
        let rows = [s("10", "idle", age: 100 * 60), s("11", "idle", age: 300 * 60, blocking: ["12"]), s("12", "idle", age: 200 * 60), s("13", "active", age: 9999 * 60)]
        let p = try XCTUnwrap(BulkKill.plan(rows, crit(.idle, minutes: 60, cap: 2)))
        XCTAssertEqual(p.sessions.map(\.id), ["11", "12"])
        XCTAssertEqual(p.totalMatching, 3)
        XCTAssertEqual(p.cappedOff, 1)
        XCTAssertEqual(p.blockers, 1)
        XCTAssertEqual(p.sql, "SELECT pg_terminate_backend(11);\nSELECT pg_terminate_backend(12);")
    }

    func testOraclePlanSQL() throws {
        let p = try XCTUnwrap(BulkKill.plan([s("42,777", "inactive", age: 7200)], crit(.idle, minutes: 60, kind: .oracle)))
        XCTAssertEqual(p.sql, "ALTER SYSTEM KILL SESSION '42,777' IMMEDIATE;")
    }

    func testCancelRuleWritesCancelSQL() throws {
        let p = try XCTUnwrap(BulkKill.plan([s("5", "active", age: 7200)], crit(.longActive, minutes: 60)))
        XCTAssertEqual(p.sql, "SELECT pg_cancel_backend(5);")
    }

    func testInvalidInputsGiveNoPlan() {
        for c in [crit(minutes: 0), crit(minutes: 1441), crit(cap: 0), crit(cap: 51), crit(user: "a\nb")] {
            XCTAssertNotNil(BulkKill.problem(c))
            XCTAssertNil(BulkKill.plan([s("1", "idle in transaction", age: 99999)], c))
        }
        XCTAssertNil(BulkKill.problem(crit()))
    }

    func testOnlySessionsThatStillMatchAreTouched() {
        let c = crit(.idle, minutes: 1)
        let preview = [s("1", "idle", age: 120), s("2", "idle", age: 120), s("3", "idle", age: 120)]
        let fresh = [s("1", "idle", age: 150), s("2", "active", age: 5) /* woke up */, /* 3 is gone */ s("9", "idle", age: 999) /* new, not in preview */]
        XCTAssertEqual(BulkKill.stillMatching(preview, fresh: fresh, c).map(\.id), ["1"])
    }
}
