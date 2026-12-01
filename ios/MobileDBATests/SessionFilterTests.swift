import XCTest
@testable import MobileDBA

final class SessionFilterTests: XCTestCase {
    private func s(_ id: String, _ state: String?) -> DBSession { DBSession(id: id, state: state) }

    private var postgres: [DBSession] {
        [s("1", "active"), s("2", "active"), s("3", "idle"), s("4", "idle in transaction"), s("5", "idle in transaction (aborted)"), s("6", "fastpath function call"), s("7", nil)]
    }

    private var oracle: [DBSession] { [s("1,1", "active"), s("2,1", "inactive"), s("3,1", "inactive"), s("4,1", "killed"), s("5,1", "cached"), s("6,1", "sniped")] }

    func testPostgresStates() {
        func ids(_ f: SessionStateFilter) -> [String] { SessionFilter.apply(postgres, f).map(\.id) }
        XCTAssertEqual(ids(.all), ["1", "2", "3", "4", "5", "6", "7"])
        XCTAssertEqual(ids(.active), ["1", "2"])
        XCTAssertEqual(ids(.inactive), ["3"], "idle in transaction is its own choice, not part of inactive")
        XCTAssertEqual(ids(.idleInTransaction), ["4", "5"], "includes the aborted variant")
    }

    func testOracleStates() {
        func ids(_ f: SessionStateFilter) -> [String] { SessionFilter.apply(oracle, f).map(\.id) }
        XCTAssertEqual(ids(.active), ["1,1"])
        XCTAssertEqual(ids(.inactive), ["2,1", "3,1"])
        XCTAssertEqual(ids(.idleInTransaction), [])
        XCTAssertEqual(ids(.all).count, 6, "killed, cached and sniped sessions are still in All")
    }

    func testStateIsMatchedCaseInsensitively() {
        XCTAssertTrue(SessionStateFilter.active.matches(s("1", "ACTIVE")))
        XCTAssertTrue(SessionStateFilter.inactive.matches(s("1", "INACTIVE")))
        XCTAssertTrue(SessionStateFilter.idleInTransaction.matches(s("1", "Idle In Transaction")))
    }

    func testUnknownStateOnlyShowsInAll() {
        let unknown = s("1", nil)
        XCTAssertTrue(SessionStateFilter.all.matches(unknown))
        for f in [SessionStateFilter.active, .inactive, .idleInTransaction] { XCTAssertFalse(f.matches(unknown), f.label) }
    }

    func testCountsMatchWhatEachChoiceShows() {
        let c = SessionFilter.counts(postgres)
        XCTAssertEqual(c[.all], 7)
        XCTAssertEqual(c[.active], 2)
        XCTAssertEqual(c[.inactive], 1)
        XCTAssertEqual(c[.idleInTransaction], 2)
        for f in SessionStateFilter.allCases { XCTAssertEqual(c[f], SessionFilter.apply(postgres, f).count, f.label) }
    }

    func testIdleInTransactionIsOfferedOnPostgresOnly() {
        XCTAssertTrue(SessionStateFilter.choices(for: .postgres).contains(.idleInTransaction))
        XCTAssertFalse(SessionStateFilter.choices(for: .oracle).contains(.idleInTransaction))
        XCTAssertEqual(SessionStateFilter.choices(for: .oracle), [.all, .active, .inactive])
    }

    func testFilteringKeepsOrderAndDoesNotChangeSessions() {
        let list = [s("3", "idle"), s("1", "active"), s("2", "idle")]
        XCTAssertEqual(SessionFilter.apply(list, .inactive).map(\.id), ["3", "2"], "the caller's order (longest first) is kept")
        XCTAssertEqual(SessionFilter.apply(list, .all), list)
    }
}
