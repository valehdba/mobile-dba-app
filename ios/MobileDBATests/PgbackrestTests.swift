import XCTest
@testable import MobileDBA

/// F47: reading pgBackRest's JSON, the rules, and the fixed command. Pure.
final class PgbackrestTests: XCTestCase {
    private func json(stop: Int, type: String = "full", error: Bool = false, status: Int = 0, message: String = "ok", archive: Bool = true, archiveMax: String = "000000010000000000000009",
                      archiveStop: String = "000000010000000000000008", extraBackups: String = "", repoCode: Int = 0) -> String {
        """
        some banner text
        [{"archive":[\(archive ? "{\"database\":{\"id\":1,\"repo-key\":1},\"id\":\"15-1\",\"max\":\"\(archiveMax)\",\"min\":\"000000010000000000000001\"}" : "")],
          "backup":[\(extraBackups){"archive":{"start":"000000010000000000000007","stop":"\(archiveStop)"},"backrest":{"format":5,"version":"2.45"},"database":{"id":1,"repo-key":1},
          "error":\(error),"info":{"delta":24316343,"repository":{"delta":2969512,"size":2969512},"size":24316343},"label":"20260101-000000F","prior":null,"reference":null,
          "timestamp":{"start":\(stop - 60),"stop":\(stop)},"type":"\(type)"}],
          "cipher":"none","db":[{"id":1,"repo-key":1,"system-id":7147,"version":"15"}],"name":"demo",
          "repo":[{"cipher":"none","key":1,"status":{"code":\(repoCode),"message":"\(repoCode == 0 ? "ok" : "missing stanza path")"}}],
          "status":{"code":\(status),"lock":{"backup":{"held":false}},"message":"\(message)"}}]
        """
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func stanza(_ j: String) throws -> BackrestStanza { try XCTUnwrap(Pgbackrest.parse(j).first) }
    private func texts(_ s: BackrestStanza, limits: Pgbackrest.Limits = Pgbackrest.Limits()) -> [String] { Pgbackrest.findings(s, limits: limits, now: now).map(\.text) }

    func testItReadsWhatPgbackrestPrintsEvenWithANoticeBeforeIt() throws {
        let s = try stanza(json(stop: 1_800_000_000 - 3600))
        XCTAssertEqual(s.name, "demo"); XCTAssertEqual(s.statusCode, 0); XCTAssertEqual(s.backups.count, 1)
        XCTAssertEqual(s.last?.type, "full"); XCTAssertEqual(s.last?.repoSize, 2_969_512); XCTAssertEqual(s.last?.size, 24_316_343)
        XCTAssertEqual(s.archiveMax, "000000010000000000000009"); XCTAssertEqual(s.archiveCount, 1)
        XCTAssertEqual(s.last?.archiveStop, "000000010000000000000008"); XCTAssertFalse(s.backupRunning)
    }
    func testAFreshFullBackupWithAnArchiveHasNothingToReport() throws {
        XCTAssertEqual(texts(try stanza(json(stop: 1_800_000_000 - 3600))), [])
    }
    func testAgeIsAWarningThenCritical() throws {
        let warn = texts(try stanza(json(stop: 1_800_000_000 - 3 * 86_400)))
        XCTAssertEqual(warn.count, 1); XCTAssertTrue(warn[0].contains("older than the 48 h limit"), warn[0])
        XCTAssertEqual(Pgbackrest.findings(try stanza(json(stop: 1_800_000_000 - 3 * 86_400)), now: now).first?.severity, .warning)
        XCTAssertEqual(Pgbackrest.findings(try stanza(json(stop: 1_800_000_000 - 7 * 86_400)), now: now).first?.severity, .critical, "three times the limit")
        XCTAssertTrue(texts(try stanza(json(stop: 1_800_000_000 - 3 * 86_400)), limits: Pgbackrest.Limits(warnHours: 96)).isEmpty, "the limit is the user's")
    }
    func testAFailedBackupIsCritical() throws {
        let f = Pgbackrest.findings(try stanza(json(stop: 1_800_000_000 - 3600, error: true)), now: now)
        XCTAssertEqual(f.first?.severity, .critical); XCTAssertTrue(f[0].text.contains("finished with errors"))
    }
    func testNoFullBackupAndNoArchiveAndArchiveBehind() throws {
        XCTAssertTrue(texts(try stanza(json(stop: 1_800_000_000 - 3600, type: "incr"))).joined().contains("no full backup"))
        let noArchive = Pgbackrest.findings(try stanza(json(stop: 1_800_000_000 - 3600, archive: false)), now: now)
        XCTAssertEqual(noArchive.first?.severity, .critical); XCTAssertTrue(noArchive[0].text.contains("no archived WAL"))
        let behind = texts(try stanza(json(stop: 1_800_000_000 - 3600, archiveMax: "000000010000000000000005", archiveStop: "000000010000000000000008")))
        XCTAssertTrue(behind.joined().contains("archiving is behind"), behind.joined())
    }
    func testStanzaAndRepositoryProblemsComeThrough() throws {
        let s = try stanza(json(stop: 1_800_000_000 - 3600, status: 2, message: "no valid backups", repoCode: 1))
        let t = texts(s).joined(separator: "\n")
        XCTAssertTrue(t.contains("no valid backups") && t.contains("repository 1: missing stanza path"), t)
        XCTAssertEqual(Pgbackrest.findings(try stanza(json(stop: 1_800_000_000 - 3600, status: 4, message: "different across repos")), now: now).first?.severity, .warning)
    }
    func testNoBackupAtAllIsCriticalWhenTheStanzaIsOtherwiseFine() throws {
        let j = #"[{"archive":[],"backup":[],"name":"empty","repo":[],"status":{"code":0,"lock":{"backup":{"held":true}},"message":"ok"}}]"#
        let s = try stanza(j)
        XCTAssertTrue(s.backupRunning)
        XCTAssertTrue(texts(s).joined().contains("no backup at all"))
    }
    func testBracketsInABannerOrAfterTheJsonDoNotBreakTheRead() throws {
        let j = json(stop: 1_800_000_000 - 3600)
        let banner = "Last login [from 10.0.0.5]\n[sudo] password for postgres: \n" + j + "\nConnection to host [closed]\n"
        XCTAssertEqual(try Pgbackrest.parse(banner).first?.name, "demo")
        XCTAssertEqual(try Pgbackrest.parse("[notice] backups run at night\n[]\n").count, 0, "an empty list after a bracketed notice")
    }
    func testOtherOutputIsAnErrorWithTheFirstLine() {
        XCTAssertThrowsError(try Pgbackrest.parse("bash: pgbackrest: command not found\n")) { XCTAssertTrue($0.localizedDescription.contains("command not found")) }
        XCTAssertThrowsError(try Pgbackrest.parse("")) { XCTAssertTrue($0.localizedDescription.contains("printed nothing")) }
        XCTAssertThrowsError(try Pgbackrest.parse("[not json]"))
        XCTAssertEqual(try Pgbackrest.parse("[]").count, 0)
    }

    // MARK: the command

    func testTheCommandIsFixedAndOnlyCheckedPiecesAreAdded() throws {
        XCTAssertEqual(try Pgbackrest.command(runAs: "", stanza: "").get(), "pgbackrest info --output=json")
        XCTAssertEqual(try Pgbackrest.command(runAs: "postgres", stanza: "main-1.x").get(), "sudo -n -u postgres pgbackrest info --output=json --stanza=main-1.x")
        for bad in ["x; rm -rf /", "a b", "$(id)", "`id`", "-oFoo", "x|y", "a\nb", "Root", "", String(repeating: "a", count: 40)] where !bad.isEmpty {
            XCTAssertThrowsError(try Pgbackrest.command(runAs: bad, stanza: "").get(), "user \(bad)")
        }
        for bad in ["x; id", "--repo=1", "-x", "a b", "$(id)", "a'b", "a\"b", "a&b", "a>b", String(repeating: "a", count: 70)] {
            XCTAssertThrowsError(try Pgbackrest.command(runAs: "", stanza: bad).get(), "stanza \(bad)")
        }
    }
    func testExitStatusIsReadFromTheCloseMessage() {
        XCTAssertEqual(BackupRunner.exitStatus(from: "The session ended (exit status 127)."), 127)
        XCTAssertNil(BackupRunner.exitStatus(from: nil)); XCTAssertNil(BackupRunner.exitStatus(from: "boom"))
    }
}
