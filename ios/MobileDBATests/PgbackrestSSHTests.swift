import XCTest
@testable import MobileDBA

/// F47 over a real OpenSSH server with a stand-in for pgbackrest (TEST_RUNNER_HOLD_BKP=1, BKP_SSH_PORT, BKP_SSH_USER, BKP_KEY_FILE, BKP_FINGERPRINT,
/// BKP_FAKE_FRESH, BKP_FAKE_STALE = scripts that print pgBackRest JSON, BKP_FAKE_FAIL = a script that prints an error and exits 3).
final class PgbackrestSSHTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func target() throws -> (SSHTarget, String) {
        guard env["HOLD_BKP"] != nil, let port = env["BKP_SSH_PORT"].flatMap(Int.init), let user = env["BKP_SSH_USER"], let keyFile = env["BKP_KEY_FILE"], let fp = env["BKP_FINGERPRINT"],
              let key = try? String(contentsOfFile: keyFile, encoding: .utf8) else { throw XCTSkip("HOLD_BKP / BKP_* not set") }
        return (SSHTarget(host: "127.0.0.1", port: port, username: user, password: "", privateKey: key), fp)
    }

    func testAFreshBackupIsReadOverSSH() async throws {
        let (t, fp) = try target()
        let stanzas = try await BackupRunner.check(t, runAs: "", stanza: "", trusted: fp, executable: try XCTUnwrap(env["BKP_FAKE_FRESH"]))
        XCTAssertEqual(stanzas.map(\.name), ["demo"])
        XCTAssertTrue(Pgbackrest.findings(stanzas[0]).isEmpty, Pgbackrest.findings(stanzas[0]).map(\.text).joined())
    }
    func testAStaleBackupIsFlagged() async throws {
        let (t, fp) = try target()
        let stanzas = try await BackupRunner.check(t, runAs: "", stanza: "demo", trusted: fp, executable: try XCTUnwrap(env["BKP_FAKE_STALE"]))
        XCTAssertEqual(Pgbackrest.findings(stanzas[0]).first?.severity, .critical)
    }
    func testAnUnknownKeyIsNotTrustedAndAChangedOneIsRefused() async throws {
        let (t, fp) = try target()
        do { _ = try await BackupRunner.check(t, runAs: "", stanza: "", trusted: nil, executable: try XCTUnwrap(env["BKP_FAKE_FRESH"])); XCTFail("must refuse") }
        catch let e as BackupError { XCTAssertEqual(e, .notTrusted) }
        do { _ = try await BackupRunner.check(t, runAs: "", stanza: "", trusted: "SHA256:other", executable: try XCTUnwrap(env["BKP_FAKE_FRESH"])); XCTFail("must refuse") }
        catch { XCTAssertFalse(error is BackupError && (error as? BackupError) == .notTrusted); XCTAssertNotEqual(fp, "SHA256:other") }
    }
    func testAFailingCommandSaysSo() async throws {
        let (t, fp) = try target()
        do { _ = try await BackupRunner.check(t, runAs: "", stanza: "", trusted: fp, executable: try XCTUnwrap(env["BKP_FAKE_FAIL"])); XCTFail("must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("exit status 3") && error.localizedDescription.contains("repo unreachable"), error.localizedDescription) }
    }
    func testASettingThatIsNotPlainNeverReachesTheServer() async throws {
        let (t, fp) = try target()
        do { _ = try await BackupRunner.check(t, runAs: "x; touch /tmp/mdba-pwned", stanza: "", trusted: fp); XCTFail("must refuse") }
        catch { XCTAssertTrue(error is BackupError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/mdba-pwned"))
    }
}
