import XCTest
@testable import MobileDBA

/// F34: grouping the sessions by user, application, client or database, and what is said about them.
final class ConnectionGroupsTests: XCTestCase {
    private var next = 0
    private func s(_ user: String?, app: String? = "", client: String? = "10.0.0.5/32", db: String? = "shop", state: String? = "idle", secs: Double? = 5) -> DBSession {
        next += 1
        return DBSession(id: "\(next)", user: user, database: db, application: app, client: client, state: state, waitEvent: nil, durationSeconds: secs, query: nil, blockedBy: [], blocking: [])
    }

    func testStatesAreRecognisedForBothDatabases() {
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "active")), .active)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "idle")), .idle)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "inactive")), .idle, "Oracle's word for idle")
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "ACTIVE")), .active)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "idle in transaction")), .idleInTransaction)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "idle in transaction (aborted)")), .idleInTransaction)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "fastpath function call")), .other)
        XCTAssertEqual(ConnectionGroups.state(s("a", state: nil)), .unknown, "a user who may not see it")
        XCTAssertEqual(ConnectionGroups.state(s("a", state: "")), .unknown)
    }

    func testGroupingByEachKeyAndTheOrder() {
        let list = [s("app_rw", app: "billing", client: "10.0.0.5/32"), s("app_rw", app: "billing", client: "10.0.0.6/32"), s("app_rw", app: "reports", client: "10.0.0.5/32", db: "dwh"),
                    s("ana", app: "", client: nil, state: "active")]
        let byUser = ConnectionGroups.group(list, by: .user)
        XCTAssertEqual(byUser.map(\.key), ["app_rw", "ana"]); XCTAssertEqual(byUser.map(\.total), [3, 1])
        let byApp = ConnectionGroups.group(list, by: .application)
        XCTAssertEqual(byApp.map(\.key), ["billing", "(none)", "reports"].sorted { a, b in
            byApp.first { $0.key == a }!.total != byApp.first { $0.key == b }!.total ? byApp.first { $0.key == a }!.total > byApp.first { $0.key == b }!.total : a < b })
        XCTAssertEqual(byApp.first?.key, "billing"); XCTAssertEqual(byApp.first?.total, 2)
        let byClient = ConnectionGroups.group(list, by: .client)
        XCTAssertEqual(byClient.first?.key, "10.0.0.5", "the netmask PostgreSQL appends is dropped"); XCTAssertEqual(byClient.first?.total, 2)
        XCTAssertTrue(byClient.contains { $0.key == ConnectionGroups.local }, "no address: a local socket")
        XCTAssertEqual(ConnectionGroups.group(list, by: .database).map(\.total), [3, 1])
    }

    func testEveryGroupCountsItsStatesAndTheOldestIdleTransaction() {
        let g = ConnectionGroup(key: "x", sessions: [s("a", state: "active", secs: 12), s("a", state: "idle"), s("a", state: "idle"),
                                                      s("a", state: "idle in transaction", secs: 400), s("a", state: "idle in transaction", secs: 900), s("a", state: nil)])
        XCTAssertEqual(g.total, 6); XCTAssertEqual(g.active, 1); XCTAssertEqual(g.idle, 2); XCTAssertEqual(g.idleInTransaction, 2); XCTAssertEqual(g.other, 1)
        XCTAssertEqual(g.oldestIdleInTransaction, 900); XCTAssertEqual(g.longestActive, 12)
        XCTAssertNil(ConnectionGroup(key: "y", sessions: [s("a")]).oldestIdleInTransaction)
    }

    func testTheSentencesSayWhatMatters() {
        var list: [DBSession] = (0 ..< 45).map { _ in s("pool", state: "idle") }
        list += (0 ..< 5).map { _ in s("batch", state: "idle in transaction", secs: 1_800) }
        list += [s("other", state: nil)]
        let groups = ConnectionGroups.group(list, by: .user)
        let totals = ConnectionGroups.totals(list)
        XCTAssertEqual(totals.total, 51); XCTAssertEqual(totals.idleInTransaction, 5); XCTAssertEqual(totals.unknown, 1)
        let notes = ConnectionGroups.findings(groups, totals: totals, limit: 100)
        XCTAssertEqual(notes[0], "51 of 100 connections in use (51 %), 49 free.")
        XCTAssertTrue(notes.contains("pool holds 45 % of all the connections the server allows."), notes.joined(separator: "\n"))
        XCTAssertTrue(notes.contains { $0.hasPrefix("batch has 5 sessions idle in a transaction, the oldest for 30m") }, notes.joined(separator: "\n"))
        XCTAssertTrue(notes.contains { $0.contains("1 session of other users show no state") || $0.contains("1 session of other users") }, notes.joined(separator: "\n"))
        XCTAssertTrue(ConnectionGroups.findings(groups, totals: totals, limit: nil).first?.hasPrefix("batch") == true, "without a limit there is no usage line")
        let quiet = ConnectionGroups.findings(ConnectionGroups.group([s("a"), s("b")], by: .user), totals: ConnectionGroups.totals([s("a"), s("b")]), limit: 100)
        XCTAssertEqual(quiet, ["2 of 100 connections in use (2 %), 98 free."])
    }

    func testAShortIdleTransactionIsNotWorthASentence() {
        let list = [s("a", state: "idle in transaction", secs: 20)]
        XCTAssertTrue(ConnectionGroups.findings(ConnectionGroups.group(list, by: .user), totals: ConnectionGroups.totals(list), limit: nil).isEmpty)
    }
}
