import XCTest
import OracleNIO
@testable import MobileDBA

/// F84: undo usage per session. The rules (pure), then a real Oracle (TEST_RUNNER_HOLD_ORAUNDO=1 and DIRECT_ORA_HOST / PORT / SERVICE / USER / PASSWORD of a user that can read v$transaction).
final class OracleUndoTests: XCTestCase {
    private func s(_ sid: Int, bytes blocks: Int64, user: String? = "APP", status: String = "ACTIVE", age: Double = 60, rbs: String = "_SYSSMU1_1$") -> UndoSession {
        UndoSession(sid: sid, serial: sid * 10, username: user, sessionStatus: status, program: "sqlplus", machine: "host1", sqlID: nil,
                    rollbackSegment: rbs, usedBlocks: blocks, usedRecords: blocks * 2, ageSeconds: age, blockSize: 8192)
    }
    private let gib: Int64 = 1_073_741_824 / 8192       // blocks in a GiB at 8 KiB

    func testIdIsSidAndSerialAndBytesUseTheBlockSize() {
        let x = s(42, bytes: 100)
        XCTAssertEqual(x.id, "42,420"); XCTAssertEqual(x.bytes, 100 * 8192)
    }
    func testRankedBiggestFirstWithAStableTieBreak() {
        let r = UndoRules.ranked([s(5, bytes: 10), s(3, bytes: 99), s(2, bytes: 10)])
        XCTAssertEqual(r.map(\.sid), [3, 2, 5])
        XCTAssertEqual(UndoRules.totalBytes(r), 119 * 8192)
        XCTAssertEqual(UndoRules.ranked([]), [])
    }
    func testBySegmentAddsUpPerRollbackSegment() {
        let g = UndoRules.bySegment([s(1, bytes: 10, rbs: "A"), s(2, bytes: 30, rbs: "B"), s(3, bytes: 5, rbs: "A")])
        XCTAssertEqual(g.map(\.segment), ["B", "A"]); XCTAssertEqual(g[1].sessions, 2); XCTAssertEqual(g[1].bytes, 15 * 8192)
    }
    func testBigTransactionsAreWarnedAboutAtOneAndTenGiB() {
        XCTAssertTrue(UndoRules.assess([s(1, bytes: gib - 1)]).isEmpty, "just under 1 GiB is fine")
        let w = UndoRules.assess([s(1, bytes: gib)]); XCTAssertEqual(w.map(\.severity), [.warning]); XCTAssertTrue(w[0].text.contains("GiB"), w[0].text)
        XCTAssertEqual(UndoRules.assess([s(1, bytes: 10 * gib)]).map(\.severity), [.critical])
        XCTAssertTrue(UndoRules.assess([s(7, bytes: 10 * gib)])[0].text.contains("Session 7,70 (APP)"))
    }
    func testIdleSessionHoldingATransactionIsWarnedAboutAfterAnHourButAnActiveOneIsNot() {
        XCTAssertTrue(UndoRules.assess([s(1, bytes: 1, status: "INACTIVE", age: 3599)]).isEmpty)
        XCTAssertEqual(UndoRules.assess([s(1, bytes: 1, status: "INACTIVE", age: 3600)]).map(\.severity), [.warning])
        XCTAssertTrue(UndoRules.assess([s(1, bytes: 1, status: "ACTIVE", age: 99_999)]).isEmpty, "a busy session is not 'idle'")
    }
    func testWorstComesFirstAndABackgroundSessionHasNoName() {
        let i = UndoRules.assess([s(1, bytes: 1, status: "INACTIVE", age: 7200), s(2, bytes: 11 * gib, user: nil)])
        XCTAssertEqual(i.first?.severity, .critical); XCTAssertEqual(i.count, 2); XCTAssertEqual(UndoRules.who(s(2, bytes: 1, user: nil)), "Session 2,20")
    }
    func testTheToolIsOracleOnlyAndInTheStorageGroup() {
        XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.undo)); XCTAssertFalse(DatabaseTool.available(for: .postgres).contains(.undo))
        XCTAssertEqual(DatabaseTool.undo.group, .storage)
    }
    func testTheQueryReadsOnlyTheThreeViews() {
        let q = OracleDirect.undoSQL.lowercased()
        XCTAssertTrue(q.contains("v$transaction") && q.contains("v$session") && q.contains("v$rollname"))
        for bad in ["insert ", "update ", "delete ", "drop ", "alter ", "dba_"] { XCTAssertFalse(q.contains(bad), bad) }
    }

    // MARK: a real Oracle

    private let env = ProcessInfo.processInfo.environment
    func testRealOracleShowsAnOpenTransactionWithItsSessionId() async throws {
        guard env["HOLD_ORAUNDO"] != nil, let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("HOLD_ORAUNDO / DIRECT_ORA_* not set") }
        var db = DirectDatabase(); db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.name = "ora"
        db.username = env["DIRECT_ORA_USER"]!
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let UndoHolder = UndoHolderBox()
        let table = "MDBA_UNDO_" + String(UUID().uuidString.prefix(8)).replacingOccurrences(of: "-", with: "")
        // A second connection opens a transaction that writes a few thousand rows and keeps it open.
        let holder = Task {
            try await OracleDirect.withConnection(db, password: pw) { c in
                _ = try await OracleDirect.rows(c, "CREATE GLOBAL TEMPORARY TABLE \(table) (n NUMBER, pad VARCHAR2(200)) ON COMMIT PRESERVE ROWS")
                _ = try await OracleDirect.rows(c, "INSERT INTO \(table) SELECT level, RPAD('x', 200, 'x') FROM dual CONNECT BY level <= 20000")
                _ = try await OracleDirect.rows(c, "UPDATE \(table) SET pad = RPAD('y', 200, 'y')")
                let mine = try await OracleDirect.rows(c, "SELECT SYS_CONTEXT('USERENV', 'SID') AS SID FROM dual").first?["SID"].decode(String.self)
                UndoHolder.sid = Int(mine ?? "")
                try await Task.sleep(nanoseconds: 12_000_000_000)
                _ = try await OracleDirect.rows(c, "ROLLBACK")
                _ = try await OracleDirect.rows(c, "TRUNCATE TABLE \(table)")
                _ = try await OracleDirect.rows(c, "DROP TABLE \(table)")
            }
        }
        defer { holder.cancel() }
        var found: UndoSession?
        for _ in 0..<20 where found == nil {
            try await Task.sleep(nanoseconds: 500_000_000)
            if let sid = UndoHolder.sid { found = try await OracleDirect.undoUsage(db, password: pw).first { $0.sid == sid } }
        }
        let u = try XCTUnwrap(found, "the holder's transaction is listed under its own session id")
        XCTAssertGreaterThan(u.usedBlocks, 0); XCTAssertGreaterThan(u.bytes, 0); XCTAssertFalse(u.rollbackSegment.isEmpty); XCTAssertEqual(u.username, db.username.uppercased())
        XCTAssertEqual(u.sessionStatus, "INACTIVE"); XCTAssertGreaterThanOrEqual(u.ageSeconds, 0)
        let all = try await OracleDirect.undoUsage(db, password: pw)
        XCTAssertEqual(UndoRules.ranked(all).first?.bytes, all.map(\.bytes).max())
        _ = try await holder.value
        let after = try await OracleDirect.undoUsage(db, password: pw)
        XCTAssertFalse(after.contains { $0.sid == UndoHolder.sid }, "gone after the rollback")
    }
}

private final class UndoHolderBox: @unchecked Sendable { private let l = NSLock(); private var v: Int?; var sid: Int? { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } } }
