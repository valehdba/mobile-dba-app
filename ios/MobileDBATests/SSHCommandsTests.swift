import XCTest
@testable import MobileDBA

/// F48: saved SSH commands.
@MainActor
final class SSHCommandsTests: XCTestCase {
    private func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("sshcmd-\(UUID().uuidString).json") }

    func testACommandIsOneLineWithNoControlCharacters() {
        XCTAssertNil(SSHCommandRules.textProblem("df -h"))
        XCTAssertNil(SSHCommandRules.textProblem("ps aux | grep 'a\tb'"), "a tab is fine")
        for bad in ["", "   ", "df -h\nrm -rf /", "df -h\r", "echo \u{1B}[2J", "a\u{0}b", "a\u{7F}", "a\u{85}b", "a\u{2028}b", String(repeating: "x", count: 501)] {
            XCTAssertNotNil(SSHCommandRules.textProblem(bad), bad.debugDescription)
        }
    }
    func testSavingTrimsReplacesByNameAndPutsTheNewestFirst() {
        var r = SSHCommandRules.saving(name: "  Disk   space ", text: "  df -h  ", into: [])
        XCTAssertNil(r.problem); XCTAssertEqual(r.list.map(\.name), ["Disk space"]); XCTAssertEqual(r.list[0].text, "df -h")
        r = SSHCommandRules.saving(name: "Memory", text: "free -h", into: r.list)
        r = SSHCommandRules.saving(name: "disk SPACE", text: "df -h /var", into: r.list)
        XCTAssertEqual(r.list.map(\.name), ["disk SPACE", "Memory"], "same name ignoring case replaces")
        XCTAssertNotNil(SSHCommandRules.saving(name: "", text: "x", into: []).problem)
        XCTAssertNotNil(SSHCommandRules.saving(name: "n", text: "a\nb", into: []).problem)
    }
    func testAtMostFiftyCommands() {
        var list: [SSHCommand] = []
        for i in 0 ..< 50 { list = SSHCommandRules.saving(name: "c\(i)", text: "echo \(i)", into: list).list }
        XCTAssertEqual(list.count, 50)
        XCTAssertNotNil(SSHCommandRules.saving(name: "one more", text: "echo", into: list).problem)
        XCTAssertNil(SSHCommandRules.saving(name: "c3", text: "echo changed", into: list).problem, "replacing one is fine at the limit")
    }
    func testTheKeystrokesHaveTheEnterKeyOnlyWhenRunning() {
        let c = SSHCommand(name: "n", text: "df -h")
        XCTAssertEqual(SSHCommandRules.keystrokes(c, run: false), "df -h"); XCTAssertEqual(SSHCommandRules.keystrokes(c, run: true), "df -h\r")
    }
    func testTheStartersAreReadOnlyOneLiners() {
        for s in SSHCommandRules.starters {
            XCTAssertNil(SSHCommandRules.textProblem(s.text), s.name)
            XCTAssertFalse(["rm ", "kill", "mv ", "dd ", "drop", "delete", "truncate", "> /"].contains { s.text.contains($0) }, s.text)
        }
        XCTAssertEqual(Set(SSHCommandRules.starters.map(\.name)).count, SSHCommandRules.starters.count)
    }
    func testTheStoreKeepsItsFileAndDropsAHandEditedLine() throws {
        let url = tmp(); defer { try? FileManager.default.removeItem(at: url) }
        let s = SSHCommands(url: url)
        XCTAssertNil(s.save(name: "Disk", text: "df -h")); XCTAssertNotNil(s.save(name: "Bad", text: "a\nb"))
        s.flush()
        XCTAssertEqual(SSHCommands(url: url).items.map(\.name), ["Disk"])
        let evil = [SSHCommand(name: "Evil", text: "ls\nrm -rf /"), SSHCommand(name: "Fine", text: "ls")]
        try JSONEncoder().encode(evil).write(to: url)
        XCTAssertEqual(SSHCommands(url: url).items.map(\.name), ["Fine"], "a damaged or edited file cannot put a newline in")
        let t = SSHCommands(url: url); t.delete(t.items[0].id); XCTAssertTrue(t.items.isEmpty)
    }
    func testADamagedFileGivesAnEmptyList() throws {
        let url = tmp(); defer { try? FileManager.default.removeItem(at: url) }
        try Data("not json".utf8).write(to: url)
        XCTAssertTrue(SSHCommands(url: url).items.isEmpty)
    }
}
