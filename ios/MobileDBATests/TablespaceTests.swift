import XCTest
@testable import MobileDBA

/// The storage logic with no database: usage math and thresholds, and the DDL builders (what may and may not be turned into SQL).
final class TablespaceTests: XCTestCase {
    private let mib: Int64 = 1_048_576

    private func ts(_ name: String = "USERS", contents: String = "PERMANENT", status: String = "ONLINE", bigfile: Bool = false,
                    allocated: Int64, max: Int64, free: Int64) -> TablespaceInfo {
        TablespaceInfo(name: name, contents: contents, status: status, blockSize: 8192, bigfile: bigfile,
                       allocatedBytes: allocated * mib, maxBytes: max * mib, freeBytes: free * mib)
    }

    private func file(_ name: String = "/u01/oradata/users01.dbf", temp: Bool = false, bytes: Int64 = 100) -> DataFileInfo {
        DataFileInfo(id: 4, name: name, isTemp: temp, bytes: bytes * mib, maxBytes: bytes * mib, autoextend: false, nextBytes: 0, freeBytes: 0, status: "AVAILABLE")
    }

    // MARK: usage

    func testUsedFreeAndGrowthAddUp() {
        let t = ts(allocated: 100, max: 400, free: 30)
        XCTAssertEqual(t.usedBytes, 70 * mib)
        XCTAssertEqual(t.growthBytes, 300 * mib)
        XCTAssertEqual(t.capacityBytes, 400 * mib)
        XCTAssertEqual(t.usedFractionOfCapacity, 70.0 / 400.0, accuracy: 1e-9)
        XCTAssertEqual(t.usedFractionOfAllocated, 0.7, accuracy: 1e-9)
    }

    func testAutoextendHeadroomKeepsAFullLookingTablespaceOk() {
        XCTAssertEqual(ts(allocated: 100, max: 100, free: 3).severity, .critical)   // 97 % of a fixed size
        XCTAssertEqual(ts(allocated: 100, max: 1000, free: 3).severity, .ok)        // 97 % of what is allocated, but it can grow
    }

    func testSeverityThresholds() {
        XCTAssertEqual(ts(allocated: 100, max: 100, free: 16).severity, .ok)        // 84 %
        XCTAssertEqual(ts(allocated: 100, max: 100, free: 15).severity, .warning)   // 85 %
        XCTAssertEqual(ts(allocated: 100, max: 100, free: 6).severity, .warning)    // 94 %
        XCTAssertEqual(ts(allocated: 100, max: 100, free: 5).severity, .critical)   // 95 %
    }

    func testEmptyAndOddInputsDoNotDivideByZero() {
        let none = ts(allocated: 0, max: 0, free: 0)
        XCTAssertEqual(none.usedFractionOfCapacity, 0)
        XCTAssertEqual(none.severity, .ok)
        XCTAssertEqual(ts(allocated: 10, max: 10, free: 50).usedBytes, 0)           // free can never be reported above allocated
    }

    func testRankedPutsTheFullestFirstAndIsStable() {
        let list = [ts("A", allocated: 100, max: 100, free: 50), ts("B", allocated: 100, max: 100, free: 2),
                    ts("C", allocated: 100, max: 100, free: 10), ts("D", allocated: 100, max: 100, free: 50)]
        XCTAssertEqual(Tablespaces.ranked(list).map(\.name), ["B", "C", "A", "D"])
    }

    func testFormatGoesUpToTiB() {
        XCTAssertEqual(Tablespaces.format(512), "512 B")
        XCTAssertEqual(Tablespaces.format(1536 * 1024), "1.5 MiB")
        XCTAssertEqual(Tablespaces.format(5 * 1024 * 1024 * 1024), "5.0 GiB")
        XCTAssertEqual(Tablespaces.format(3 * 1024 * 1024 * 1024 * 1024), "3.00 TiB")
    }

    // MARK: resize

    func testResizeBuildsTheStatementAndOnlyGrows() throws {
        let change = try StorageScript.resize(file: file(), toMiB: 250)
        XCTAssertEqual(change.sql, "ALTER DATABASE DATAFILE '/u01/oradata/users01.dbf' RESIZE 250M")
        XCTAssertEqual(change.script, change.sql + ";")
        XCTAssertTrue(change.isWellFormed)
        XCTAssertThrowsError(try StorageScript.resize(file: file(), toMiB: 100))   // same size
        XCTAssertThrowsError(try StorageScript.resize(file: file(), toMiB: 50))    // shrinking is not offered
        XCTAssertThrowsError(try StorageScript.resize(file: file(), toMiB: 0))
        XCTAssertThrowsError(try StorageScript.resize(file: file(), toMiB: StorageScript.maxMiB + 1))
    }

    func testTempfilesUseTheTempfileStatement() throws {
        XCTAssertEqual(try StorageScript.resize(file: file("/u01/temp01.dbf", temp: true), toMiB: 200).sql,
                       "ALTER DATABASE TEMPFILE '/u01/temp01.dbf' RESIZE 200M")
    }

    func testAQuoteInAFileNameCannotEscapeTheLiteral() throws {
        let change = try StorageScript.resize(file: file("/u01/o'brien.dbf"), toMiB: 200)
        XCTAssertEqual(change.sql, "ALTER DATABASE DATAFILE '/u01/o''brien.dbf' RESIZE 200M")
    }

    // MARK: add a file

    func testAddDatafileWithAutoextend() throws {
        let t = ts("USERS", allocated: 100, max: 100, free: 10)
        let a = try StorageScript.addFile(to: t, path: "/u01/oradata/users02.dbf", sizeMiB: 512, autoextend: true, nextMiB: 64, maxMiB: 4096)
        XCTAssertEqual(a.sql, "ALTER TABLESPACE \"USERS\" ADD DATAFILE '/u01/oradata/users02.dbf' SIZE 512M AUTOEXTEND ON NEXT 64M MAXSIZE 4096M")
        let b = try StorageScript.addFile(to: t, path: "/u01/oradata/users02.dbf", sizeMiB: 512, autoextend: true, nextMiB: 64, maxMiB: nil)
        XCTAssertTrue(b.sql.hasSuffix("AUTOEXTEND ON NEXT 64M MAXSIZE UNLIMITED"), b.sql)
        let c = try StorageScript.addFile(to: t, path: "/u01/oradata/users02.dbf", sizeMiB: 512, autoextend: false, nextMiB: 64, maxMiB: nil)
        XCTAssertEqual(c.sql, "ALTER TABLESPACE \"USERS\" ADD DATAFILE '/u01/oradata/users02.dbf' SIZE 512M")
        XCTAssertTrue([a, b, c].allSatisfy(\.isWellFormed))
    }

    func testAddWithNoPathLeavesTheNameToOracle() throws {
        let t = ts("USERS", allocated: 100, max: 100, free: 10)
        XCTAssertEqual(try StorageScript.addFile(to: t, path: "  ", sizeMiB: 100, autoextend: false, nextMiB: 1, maxMiB: nil).sql,
                       "ALTER TABLESPACE \"USERS\" ADD DATAFILE SIZE 100M")
        XCTAssertEqual(try StorageScript.addFile(to: t, path: nil, sizeMiB: 100, autoextend: false, nextMiB: 1, maxMiB: nil).sql,
                       "ALTER TABLESPACE \"USERS\" ADD DATAFILE SIZE 100M")
    }

    func testTempTablespaceAddsATempfile() throws {
        let t = ts("TEMP", contents: "TEMPORARY", allocated: 100, max: 100, free: 90)
        XCTAssertEqual(try StorageScript.addFile(to: t, path: "/u01/temp02.dbf", sizeMiB: 100, autoextend: false, nextMiB: 1, maxMiB: nil).sql,
                       "ALTER TABLESPACE \"TEMP\" ADD TEMPFILE '/u01/temp02.dbf' SIZE 100M")
    }

    func testAddRefusesWhatIsNotSafeOrSensible() {
        let t = ts("USERS", allocated: 100, max: 100, free: 10)
        func add(_ path: String?, size: Int = 100, auto: Bool = false, next: Int = 10, max: Int? = nil, to tablespace: TablespaceInfo? = nil) throws -> StorageChange {
            try StorageScript.addFile(to: tablespace ?? t, path: path, sizeMiB: size, autoextend: auto, nextMiB: next, maxMiB: max)
        }
        XCTAssertThrowsError(try add("/u01/x'.dbf"))                         // quote
        XCTAssertThrowsError(try add("/u01/x.dbf' SIZE 1M; DROP USER a --")) // the classic
        XCTAssertThrowsError(try add("/u01/x.dbf\nSIZE 1M"))                 // newline
        XCTAssertThrowsError(try add("/u01/x y.dbf"))                        // space
        XCTAssertThrowsError(try add("/u01/x.dbf", size: 0))
        XCTAssertThrowsError(try add("/u01/x.dbf", auto: true, next: 0))
        XCTAssertThrowsError(try add("/u01/x.dbf", size: 500, auto: true, next: 10, max: 100))   // max below size
        XCTAssertThrowsError(try add("/u01/x.dbf", to: ts("USERS\" OFFLINE --", allocated: 1, max: 1, free: 0)))   // identifier
        XCTAssertThrowsError(try add("/u01/x.dbf", to: ts("BIG", bigfile: true, allocated: 1, max: 1, free: 0)))  // one file only
    }

    // MARK: suggested file name

    func testSuggestedPathUsesTheDirectoryAndTheNextNumber() {
        let t = ts("USERS", allocated: 1, max: 1, free: 0)
        XCTAssertEqual(StorageScript.suggestedPath(for: t, existing: [file("/u01/oradata/USERS/users01.dbf")]), "/u01/oradata/USERS/users02.dbf")
        XCTAssertEqual(StorageScript.suggestedPath(for: t, existing: [file("/u01/o/users01.dbf"), file("/u01/o/users02.dbf")]), "/u01/o/users03.dbf")
        XCTAssertEqual(StorageScript.suggestedPath(for: t, existing: [file("C:\\ORADATA\\DB\\USERS01.DBF")]), "C:\\ORADATA\\DB\\users02.DBF")
        XCTAssertEqual(StorageScript.suggestedPath(for: t, existing: [file("+DATA/DB/DATAFILE/users.259.1")]), "")   // ASM: let Oracle name it
        XCTAssertEqual(StorageScript.suggestedPath(for: t, existing: []), "")
    }

    // MARK: permission flag

    func testStorageFlagDefaultsOffAndSurvivesOldSavedDatabases() throws {
        let id = UUID().uuidString
        let old = #"{"id":"\#(id)","name":"Old","kind":"oracle","host":"h","port":1521,"database":"X","username":"u","allowKill":true}"#
        var db = try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8))
        XCTAssertFalse(db.allowStorageChanges)
        XCTAssertTrue(db.allowKill)
        db.allowStorageChanges = true
        XCTAssertTrue(try JSONDecoder().decode(DirectDatabase.self, from: JSONEncoder().encode(db)).allowStorageChanges)
    }
}
