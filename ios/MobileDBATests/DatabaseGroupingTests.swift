import XCTest
@testable import MobileDBA

final class DatabaseGroupingTests: XCTestCase {
    private func db(_ name: String, group: String = "", host: String = "h") -> DirectDatabase {
        var d = DirectDatabase()
        d.name = name; d.group = group; d.host = host
        return d
    }

    // MARK: names

    func testNormalizeTrimsCollapsesAndCaps() {
        XCTAssertEqual(DatabaseGrouping.normalize("  Production  "), "Production")
        XCTAssertEqual(DatabaseGrouping.normalize("Pre   prod\n env"), "Pre prod env")
        XCTAssertEqual(DatabaseGrouping.normalize("\t \n"), "")
        XCTAssertEqual(DatabaseGrouping.normalize(String(repeating: "a", count: 100)).count, 40)
        XCTAssertEqual(DatabaseGrouping.normalize("İstehsal və test"), "İstehsal və test", "Azerbaijani letters survive")
    }

    func testTheSameGroupInAnotherCaseReusesTheExistingSpelling() {
        XCTAssertEqual(DatabaseGrouping.canonical("production", existing: ["Staging", "Production"]), "Production")
        XCTAssertEqual(DatabaseGrouping.canonical("  PRODUCTION ", existing: ["Production"]), "Production")
        XCTAssertEqual(DatabaseGrouping.canonical("Qa", existing: ["Production"]), "Qa")
        XCTAssertEqual(DatabaseGrouping.canonical("", existing: ["Production"]), "")
        XCTAssertNotEqual(DatabaseGrouping.canonical("İstehsal", existing: ["istehsal"]), "istehsal", "the Turkic dotted İ is not a plain I")
    }

    // MARK: order

    func testGroupsFollowTheSavedOrderThenAlphabeticalThenUngroupedLast() {
        let dbs = [db("a", group: "Staging"), db("b", group: "Production"), db("c", group: "Dev"), db("d", group: "QA"), db("e")]
        XCTAssertEqual(DatabaseGrouping.groups(dbs, order: []).map(\.name), ["Dev", "Production", "QA", "Staging", ""], "alphabetical when nothing was saved")
        XCTAssertEqual(DatabaseGrouping.groups(dbs, order: ["Production", "Staging"]).map(\.name), ["Production", "Staging", "Dev", "QA", ""],
                       "saved order first; groups added later follow alphabetically")
        XCTAssertEqual(DatabaseGrouping.groups(dbs, order: ["Gone", "QA", "production"]).map(\.name), ["QA", "Production", "Dev", "Staging", ""],
                       "unknown names are ignored and a different case still finds its group")
    }

    func testUngroupedDatabasesAppearOnlyWhenThereAreSome() {
        XCTAssertEqual(DatabaseGrouping.groups([db("a", group: "Prod")], order: []).map(\.name), ["Prod"])
        XCTAssertEqual(DatabaseGrouping.groups([db("a")], order: []).map(\.name), [""])
        XCTAssertEqual(DatabaseGrouping.groups([], order: ["Prod"]).count, 0)
        XCTAssertEqual(DatabaseGrouping.groups([db("a")], order: [])[0].title, "Ungrouped")
    }

    func testDatabasesInsideAGroupAreSortedByNameNaturally() {
        let dbs = [db("orders 10", group: "P"), db("Orders 2", group: "P"), db("billing", group: "P"), db("", group: "P", host: "zeta"), db("a", group: "p")]
        XCTAssertEqual(DatabaseGrouping.groups(dbs, order: [])[0].databases.map { $0.name.isEmpty ? $0.host : $0.name }, ["a", "billing", "Orders 2", "orders 10", "zeta"])
        XCTAssertEqual(DatabaseGrouping.groups(dbs, order: []).count, 1, "P and p are one group")
    }

    // MARK: rename, delete

    func testRenameChangesEveryDatabaseOfTheGroup() {
        let out = DatabaseGrouping.renamed([db("a", group: "Prod"), db("b", group: "prod"), db("c", group: "Dev")], from: "Prod", to: "Production")
        XCTAssertEqual(out.map(\.group), ["Production", "Production", "Dev"])
    }

    func testRenamingIntoAnExistingGroupMergesThem() {
        let out = DatabaseGrouping.renamed([db("a", group: "Prod"), db("b", group: "Production"), db("c", group: "Dev")], from: "Prod", to: "production")
        XCTAssertEqual(out.map(\.group), ["Production", "Production", "Dev"], "the existing spelling wins")
    }

    func testRenamingOnlyTheCaseKeepsTheNewSpelling() {
        XCTAssertEqual(DatabaseGrouping.renamed([db("a", group: "prod")], from: "prod", to: "PROD").map(\.group), ["PROD"])
    }

    func testDeletingAGroupKeepsItsDatabases() {
        let out = DatabaseGrouping.deleted([db("a", group: "Prod"), db("b", group: "Dev")], group: "prod")
        XCTAssertEqual(out.map(\.name), ["a", "b"])
        XCTAssertEqual(out.map(\.group), ["", "Dev"])
    }

    func testPrunedOrderDropsUnusedAndDuplicateNames() {
        let dbs = [db("a", group: "Prod"), db("b", group: "Dev")]
        XCTAssertEqual(DatabaseGrouping.pruned(["Gone", "Dev", "dev", "Prod"], dbs), ["Dev", "Prod"])
        XCTAssertEqual(DatabaseGrouping.pruned([], dbs), [])
    }

    // MARK: header summary

    func testGroupSummary() {
        typealias L = DatabaseStatus.Level
        XCTAssertEqual(GroupStatus.summarize([.healthy, .healthy]), GroupStatus(level: .healthy, text: "All healthy"))
        XCTAssertEqual(GroupStatus.summarize([.healthy, .critical, .unreachable, .warning, .warning]), GroupStatus(level: .critical, text: "1 critical · 1 unreachable · 2 warnings"))
        XCTAssertEqual(GroupStatus.summarize([.healthy, .warning]), GroupStatus(level: .warning, text: "1 warning"))
        XCTAssertEqual(GroupStatus.summarize([.unreachable]), GroupStatus(level: .unreachable, text: "1 unreachable"))
        XCTAssertEqual(GroupStatus.summarize([.checking, .checking]), GroupStatus(level: .checking, text: "Checking…"))
        XCTAssertEqual(GroupStatus.summarize([.healthy, .checking]), GroupStatus(level: .checking, text: "1 of 2 checked"))
        XCTAssertEqual(GroupStatus.summarize([.checking, .critical]).text, "1 critical", "a problem is reported even while others are still being checked")
        XCTAssertEqual(GroupStatus.summarize([.healthy, .limited]), GroupStatus(level: .healthy, text: "All healthy"), "limited is not a problem")
        XCTAssertEqual(GroupStatus.summarize([]), GroupStatus(level: .checking, text: "Checking…"))
    }

    // MARK: saved data

    func testDatabasesSavedBeforeGroupsLoadUngrouped() throws {
        let id = UUID().uuidString
        let old = #"{"id":"\#(id)","name":"Old","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}"#
        XCTAssertEqual(try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8)).group, "")
    }

    func testTheGroupSurvivesSavingAndLoading() throws {
        var d = db("a", group: "Production")
        d.kind = .oracle
        let back = try JSONDecoder().decode(DirectDatabase.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(back.group, "Production")
        XCTAssertEqual(back, d)
    }

    func testAMessyGroupInSavedDataIsTidied() throws {
        let id = UUID().uuidString
        let json = #"{"id":"\#(id)","name":"x","kind":"postgres","host":"h","port":1,"database":"d","username":"u","group":"  Pre   prod "}"#
        XCTAssertEqual(try JSONDecoder().decode(DirectDatabase.self, from: Data(json.utf8)).group, "Pre prod")
    }
}

/// Settings with its own storage, so the app's real saved databases are never touched.
@MainActor
final class SettingsGroupsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var saved: [DirectDatabase] = []

    override func setUp() {
        suite = "mdba-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        saved = []
    }

    override func tearDown() {
        for d in saved { Keychain.delete(d.keychainAccount) }
        defaults.removePersistentDomain(forName: suite)
    }

    private func add(_ settings: Settings, _ name: String, group: String = "") {
        var d = DirectDatabase()
        d.name = name; d.host = "h"; d.group = group
        settings.save(d, password: "pw")
        saved.append(d)
    }

    func testGroupsAndTheirOrderAreSavedAndReloaded() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Staging"); add(s, "b", group: "Production"); add(s, "c")
        XCTAssertEqual(s.groupNames, ["Production", "Staging"], "alphabetical until the user orders them")
        s.moveGroups(from: IndexSet(integer: 0), to: 2)          // Production after Staging
        XCTAssertEqual(s.groupNames, ["Staging", "Production"])
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.groups.map(\.name), ["Staging", "Production", ""])
        XCTAssertEqual(reloaded.groupOrder, ["Staging", "Production"])
    }

    func testSavingWithAnotherCaseJoinsTheExistingGroup() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Production"); add(s, "b", group: "production"); add(s, "c", group: "  PRODUCTION ")
        XCTAssertEqual(s.databases.map(\.group), ["Production", "Production", "Production"])
        XCTAssertEqual(s.groupNames, ["Production"])
    }

    func testEditingADatabaseKeepsItsOwnGroupSpelling() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "prod")
        var edited = s.databases[0]
        edited.group = "PROD"                                     // only this database is in the group, so it may change the spelling
        s.save(edited, password: "pw")
        XCTAssertEqual(s.databases[0].group, "PROD")
    }

    func testRenameKeepsThePlaceInTheOrderAndSurvivesReload() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod"); add(s, "b", group: "Dev"); add(s, "c", group: "QA")
        s.moveGroups(from: IndexSet(integer: 2), to: 0)           // QA, Dev, Prod
        s.renameGroup(from: "Dev", to: "Development")
        XCTAssertEqual(s.groupNames, ["QA", "Development", "Prod"])
        XCTAssertEqual(Settings(defaults: defaults).groupNames, ["QA", "Development", "Prod"])
    }

    func testRenamingIntoAnotherGroupMerges() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod"); add(s, "b", group: "Production")
        s.renameGroup(from: "Prod", to: "production")
        XCTAssertEqual(s.groupNames, ["Production"])
        XCTAssertEqual(s.databases.map(\.group), ["Production", "Production"])
    }

    func testRenamingToNothingOrTheSameNameChangesNothing() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod")
        s.renameGroup(from: "Prod", to: "   ")
        s.renameGroup(from: "Prod", to: "Prod")
        XCTAssertEqual(s.groupNames, ["Prod"])
    }

    func testDeletingAGroupKeepsTheDatabasesAndForgetsTheOrder() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod"); add(s, "b", group: "Dev")
        s.moveGroups(from: IndexSet(integer: 1), to: 0)
        s.deleteGroup("Dev")
        XCTAssertEqual(s.databases.count, 2, "no database was deleted")
        XCTAssertEqual(s.groupNames, ["Prod"])
        XCTAssertEqual(s.groupOrder, ["Prod"])
        XCTAssertEqual(s.groups.last?.isUngrouped, true)
        XCTAssertEqual(Settings(defaults: defaults).groups.map(\.name), ["Prod", ""])
    }

    func testFoldedGroupsAreRememberedAcrossLaunches() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod"); add(s, "b", group: "Dev"); add(s, "c")
        XCTAssertFalse(s.isCollapsed("Prod"))
        s.toggleCollapsed("Prod")
        s.toggleCollapsed("")                                    // Ungrouped can be folded too
        XCTAssertTrue(s.isCollapsed("Prod"))
        XCTAssertTrue(s.isCollapsed("prod"), "the same group in any case")
        XCTAssertFalse(s.isCollapsed("Dev"))
        let reloaded = Settings(defaults: defaults)
        XCTAssertTrue(reloaded.isCollapsed("Prod") && reloaded.isCollapsed("") && !reloaded.isCollapsed("Dev"))
        reloaded.toggleCollapsed("Prod")
        XCTAssertFalse(Settings(defaults: defaults).isCollapsed("Prod"), "unfolding is remembered too")
    }

    func testARenamedGroupStaysFolded() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Dev")
        s.toggleCollapsed("Dev")
        s.renameGroup(from: "Dev", to: "Development")
        XCTAssertTrue(s.isCollapsed("Development"))
        XCTAssertFalse(s.isCollapsed("Dev"))
        XCTAssertEqual(s.collapsedGroups, ["Development"])
    }

    func testAFoldedGroupIsForgottenWhenItEmpties() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Dev"); add(s, "b", group: "Prod")
        s.toggleCollapsed("Dev")
        s.deleteGroup("Dev")
        XCTAssertTrue(s.collapsedGroups.isEmpty)
        add(s, "c", group: "Dev")                                // a new group with the same name starts unfolded
        XCTAssertFalse(s.isCollapsed("Dev"))
    }

    func testRemovingTheLastDatabaseOfAGroupRemovesTheGroup() {
        let s = Settings(defaults: defaults)
        add(s, "a", group: "Prod"); add(s, "b", group: "Dev")
        s.moveGroups(from: IndexSet(integer: 1), to: 0)          // the user ordered them: Prod, Dev
        XCTAssertEqual(s.groupOrder, ["Prod", "Dev"])
        s.delete(s.databases[0])                                  // the only database of Prod
        XCTAssertEqual(s.groupNames, ["Dev"])
        XCTAssertEqual(s.groupOrder, ["Dev"], "the saved order forgets a group nobody is in")
    }
}
