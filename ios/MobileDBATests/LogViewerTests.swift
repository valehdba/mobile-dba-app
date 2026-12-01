import XCTest
@testable import MobileDBA

final class LogViewerTests: XCTestCase {
    private func chunk(_ lines: [String], _ cursor: LogCursor, reset: Bool = false) -> LogChunk {
        LogChunk(entries: lines.map { LogEntry(text: $0) }, cursor: cursor, reset: reset)
    }

    // MARK: severity

    func testPostgresLevels() {
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] postgres@app FATAL:  password authentication failed"), .critical)
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] PANIC:  could not write to file"), .critical)
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] postgres@app ERROR:  division by zero"), .warning)
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] WARNING:  there is no transaction in progress"), .warning)
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] LOG:  checkpoint complete"), .ok)
        XCTAssertEqual(LogSeverity.classify("2026-12-01 10:00:00.000 UTC [12] ERROR:  deadlock detected"), .warning)
        XCTAssertEqual(LogSeverity.classify("FATAL: out of memory"), .critical)
    }

    func testOracleLevels() {
        XCTAssertEqual(LogSeverity.classify("ORA-00600: internal error code, arguments: [kcbz_check_objd_typ]"), .critical)
        XCTAssertEqual(LogSeverity.classify("ORA-19809: limit exceeded for recovery files"), .critical)
        XCTAssertEqual(LogSeverity.classify("ORA-01555: snapshot too old"), .warning)
        XCTAssertEqual(LogSeverity.classify("TNS-12535: operation timed out"), .warning)
        XCTAssertEqual(LogSeverity.classify("Completed: ALTER DATABASE OPEN"), .ok)
    }

    func testAWordInsideAnotherIsNotALevel() {
        XCTAssertEqual(LogSeverity.classify("LOG:  statement: SELECT 'terror: none'"), .ok, "needs the level token, with its colon, as a separate word")
    }

    // MARK: bytes -> text

    func testHoldsBackAnUnfinishedLastLine() {
        let data = Data("first line\nsecond line\nthird li".utf8)
        let r = LogParser.complete(data, final: false)
        XCTAssertEqual(r.text, "first line\nsecond line\n")
        XCTAssertEqual(r.consumed, 23, "the cursor must stop before the unfinished line so the next read gets it whole")
        let whole = LogParser.complete(data, final: true)
        XCTAssertEqual(whole.consumed, data.count)
        XCTAssertTrue(whole.text.hasSuffix("third li"))
        XCTAssertEqual(LogParser.complete(Data("no newline yet".utf8), final: false).consumed, 0)
        XCTAssertEqual(LogParser.complete(Data(), final: false).consumed, 0)
    }

    func testMultibyteTextSurvives() {
        let data = Data("ERROR:  relation \"müştəri\" does not exist\n".utf8)
        XCTAssertEqual(LogParser.complete(data, final: false).text, "ERROR:  relation \"müştəri\" does not exist\n")
    }

    func testBrokenBytesDoNotCrash() {
        let data = Data([0x45, 0x52, 0xFF, 0xFE, 0x0A])
        XCTAssertEqual(LogParser.entries(from: LogParser.complete(data, final: true).text, dropFirstPartial: false).count, 1)
    }

    // MARK: entries

    func testContinuationLinesJoinThePreviousEntry() {
        let text = "10:00 ERROR:  syntax error\n10:00 STATEMENT:  SELECT *\n\tFROM nothing\n  WHERE x\n10:01 LOG:  done\n"
        let e = LogParser.entries(from: text, dropFirstPartial: false)
        XCTAssertEqual(e.count, 3)
        XCTAssertEqual(e[1].text, "10:00 STATEMENT:  SELECT *\n\tFROM nothing\n  WHERE x")
        XCTAssertEqual(e[0].severity, .warning)
    }

    func testAFragmentAtTheStartIsDroppedOnlyWhenAsked() {
        let text = "ragment of an older line\n10:00 LOG:  one\n10:01 LOG:  two\n"
        XCTAssertEqual(LogParser.entries(from: text, dropFirstPartial: true).map(\.text), ["10:00 LOG:  one", "10:01 LOG:  two"])
        XCTAssertEqual(LogParser.entries(from: text, dropFirstPartial: false).count, 3)
        XCTAssertEqual(LogParser.entries(from: "", dropFirstPartial: true).count, 0)
    }

    // MARK: filter and highlight

    func testSearchIsCaseInsensitiveAndEmptyShowsAll() {
        let e = ["LOG: checkpoint", "ERROR: Division by zero", "LOG: connection received"].map { LogEntry(text: $0) }
        XCTAssertEqual(LogFilter.apply(e, query: "division", problemsOnly: false).count, 1)
        XCTAssertEqual(LogFilter.apply(e, query: "  ", problemsOnly: false).count, 3)
        XCTAssertEqual(LogFilter.apply(e, query: "", problemsOnly: true).count, 1)
        XCTAssertEqual(LogFilter.apply(e, query: "log", problemsOnly: true).count, 0, "both filters apply together")
        XCTAssertEqual(LogFilter.apply(e, query: "nothing like this", problemsOnly: false).count, 0)
    }

    func testSearchTreatsTheQueryAsPlainText() {
        let e = [LogEntry(text: "ERROR: value 100% (a+b) [x] failed")]
        for q in ["100%", "(a+b)", "[x]", ".*", "a|b"] {
            XCTAssertEqual(LogFilter.apply(e, query: q, problemsOnly: false).count, q == ".*" || q == "a|b" ? 0 : 1, q)
        }
    }

    func testHighlightMarksEveryMatch() {
        let text = "error here, ERROR there, Error again"
        let marked = LogFilter.highlighted(text, query: "error")
        XCTAssertEqual(String(marked.characters), text)
        XCTAssertEqual(marked.runs.filter { $0.backgroundColor != nil }.count, 3)
        XCTAssertEqual(LogFilter.highlighted(text, query: "").runs.filter { $0.backgroundColor != nil }.count, 0)
        XCTAssertEqual(LogFilter.highlighted(text, query: "zzz").runs.filter { $0.backgroundColor != nil }.count, 0)
    }

    // MARK: buffer

    func testBufferAppendsAndKeepsTheCursor() {
        var b = LogBuffer()
        b.replace(with: chunk(["a", "b"], .offset(10)))
        b.apply(chunk(["c"], .offset(14)))
        XCTAssertEqual(b.entries.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(b.cursor, .offset(14))
    }

    func testBufferIsCappedAtTheNewestEntries() {
        var b = LogBuffer()
        b.replace(with: chunk((1 ... 4990).map(String.init), .offset(1)))
        b.apply(chunk((4991 ... 5020).map(String.init), .offset(2)))
        XCTAssertEqual(b.entries.count, LogBuffer.cap)
        XCTAssertEqual(b.entries.last?.text, "5020")
        XCTAssertEqual(b.entries.first?.text, "21")
    }

    func testRotationReplacesWhatWasOnScreen() {
        var b = LogBuffer()
        b.replace(with: chunk(["old 1", "old 2"], .offset(500)))
        b.apply(chunk(["new 1"], .offset(20), reset: true))
        XCTAssertEqual(b.entries.map(\.text), ["new 1"])
        XCTAssertEqual(b.cursor, .offset(20))
    }

    func testSkippedBytesAccumulate() {
        var b = LogBuffer()
        b.replace(with: chunk(["a"], .offset(1)))
        var c = chunk(["b"], .offset(2)); c.skippedBytes = 100
        b.apply(c); b.apply(c)
        XCTAssertEqual(b.skippedBytes, 200)
    }

    func testClearForgetsTheCursor() {
        var b = LogBuffer()
        b.replace(with: chunk(["a"], .record(5)))
        b.clear()
        XCTAssertTrue(b.entries.isEmpty)
        XCTAssertNil(b.cursor)
    }
}
