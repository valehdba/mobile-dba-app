import XCTest
@testable import MobileDBA

/// F55: the tools by purpose, the recent list and the search.
final class ToolCatalogTests: XCTestCase {
    private let pg = DatabaseTool.available(for: .postgres)
    private let ora = DatabaseTool.available(for: .oracle)

    func testEveryToolBelongsToOneGroupAndAppearsOnce() {
        for tools in [pg, ora, DatabaseTool.allCases] {
            let all = ToolCatalog.sections(tools).flatMap(\.tools)
            XCTAssertEqual(all.count, tools.count, "no tool lost, none doubled")
            XCTAssertEqual(Set(all), Set(tools))
        }
    }
    func testSectionsKeepTheFixedGroupOrderAndSkipEmptyOnes() {
        let titles = ToolCatalog.sections(pg).map(\.title)
        XCTAssertEqual(titles, ToolGroup.allCases.map(\.rawValue).filter { g in pg.contains { $0.group.rawValue == g } })
        XCTAssertEqual(ToolCatalog.sections([.health, .query]).map(\.title), ["Monitor", "Run"])
    }
    func testRecentComesFirstOnlyWithoutASearchAndIgnoresUnknownOrUnavailableTools() {
        let s = ToolCatalog.sections(pg, recent: ["topSql", "nope", "tablespaces", "health"])
        XCTAssertEqual(s.first?.title, "Recent"); XCTAssertEqual(s.first?.tools, [.topSql, .health], "an Oracle-only tool is not offered for PostgreSQL")
        XCTAssertNotEqual(ToolCatalog.sections(pg, query: "sql", recent: ["topSql"]).first?.title, "Recent")
        XCTAssertNotEqual(ToolCatalog.sections(pg).first?.title, "Recent")
    }
    func testRememberingPutsTheNewestFirstWithoutRepeatsAndCapsTheList() {
        var r: [String] = []
        for t in [DatabaseTool.health, .topSql, .health, .bloat, .xmin, .logical] { r = ToolCatalog.remembering(t, in: r) }
        XCTAssertEqual(r, ["logical", "xmin", "bloat", "health"])
    }
    func testSearchMatchesTitleGroupAndTheLocalizedName() {
        XCTAssertEqual(ToolCatalog.sections(pg, query: "vacuum").flatMap(\.tools).sorted { $0.rawValue < $1.rawValue }, pg.filter { $0.title.localizedCaseInsensitiveContains("vacuum") || $0.group.rawValue.localizedCaseInsensitiveContains("vacuum") }.sorted { $0.rawValue < $1.rawValue })
        XCTAssertTrue(ToolCatalog.sections(pg, query: "BLOAT").flatMap(\.tools).contains(.bloat), "case does not matter")
        XCTAssertTrue(ToolCatalog.sections(pg, query: "  slow  ", localized: { $0 == .topSql ? "Yavaş sorğular" : $0.title }).isEmpty, "whitespace is trimmed; no match gives no sections")
        XCTAssertEqual(ToolCatalog.sections(pg, query: "yavaş", localized: { $0 == .topSql ? "Yavaş sorğular" : $0.title }).flatMap(\.tools), [.topSql], "the name in the user's language is searched too")
        XCTAssertTrue(ToolCatalog.sections(pg, query: "replication").flatMap(\.tools).contains(.logical), "a group name finds its tools")
    }
    func testEveryToolHasATitleSymbolAndIdentifier() {
        for t in DatabaseTool.allCases { XCTAssertFalse(t.title.isEmpty); XCTAssertFalse(t.symbol.isEmpty); XCTAssertTrue(t.identifier.hasSuffix("Button"), t.identifier) }
        XCTAssertEqual(Set(DatabaseTool.allCases.map(\.identifier)).count, DatabaseTool.allCases.count, "identifiers are unique")
    }
}
