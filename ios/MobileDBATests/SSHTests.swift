import XCTest
@testable import MobileDBA

/// SSH settings, host-key trust and the login itself. The last group needs a real OpenSSH server and is skipped without it:
///   TEST_RUNNER_SSH_HOST/PORT/USER/PASSWORD and TEST_RUNNER_SSH_FINGERPRINT (what `ssh-keygen -lf` prints for its ed25519 key).
@MainActor
final class SSHTests: XCTestCase {
    // MARK: settings

    func testSSHIsOffByDefaultAndNeedsNothing() {
        let s = SSHSettings()
        XCTAssertFalse(s.enabled)
        XCTAssertNil(s.validationProblem(dbHost: "", password: ""), "switched off: nothing to check")
        XCTAssertEqual(s.port, 22)
    }

    func testSSHValidationAsksForEachMissingPiece() {
        var s = SSHSettings(); s.enabled = true
        XCTAssertEqual(s.validationProblem(dbHost: "", password: "x"), "Enter the SSH host (or the database host).")
        XCTAssertEqual(s.validationProblem(dbHost: "db1", password: "x"), "Enter the SSH user name.")
        s.username = "root"
        XCTAssertEqual(s.validationProblem(dbHost: "db1", password: ""), "Enter the SSH password.")
        XCTAssertNil(s.validationProblem(dbHost: "db1", password: "x"))
        s.port = 0
        XCTAssertNotNil(s.validationProblem(dbHost: "db1", password: "x"))
        s.port = 70000
        XCTAssertNotNil(s.validationProblem(dbHost: "db1", password: "x"))
    }

    func testSSHHostDefaultsToTheDatabaseHost() {
        var s = SSHSettings(); s.enabled = true
        XCTAssertEqual(s.effectiveHost(dbHost: " db1.example "), "db1.example")
        s.host = " jump.example "
        XCTAssertEqual(s.effectiveHost(dbHost: "db1"), "jump.example")
    }

    func testDatabaseFormBlocksSavingWhenSSHIsIncomplete() {
        var d = DirectDatabase()
        d.name = "n"; d.host = "h"; d.database = "d"; d.username = "u"
        XCTAssertNil(d.validationProblem(password: "pw"))
        d.ssh.enabled = true
        XCTAssertNotNil(d.validationProblem(password: "pw", sshPassword: ""))
        d.ssh.username = "ops"
        XCTAssertNil(d.validationProblem(password: "pw", sshPassword: "sshpw"))
    }

    func testDatabasesSavedBeforeSSHExistedStillLoad() throws {
        let old = #"{"id":"11111111-1111-1111-1111-111111111111","name":"old","kind":"postgres","host":"h","port":5432,"database":"d","username":"u"}"#
        let d = try JSONDecoder().decode(DirectDatabase.self, from: Data(old.utf8))
        XCTAssertEqual(d.ssh, SSHSettings())
        let round = try JSONDecoder().decode(DirectDatabase.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(round, d)
    }

    func testSSHPasswordIsNeverInTheSavedSettings() throws {
        var d = DirectDatabase(); d.ssh.enabled = true; d.ssh.username = "ops"
        let json = String(decoding: try JSONEncoder().encode(d), as: UTF8.self)
        XCTAssertFalse(json.lowercased().contains("password"))
    }

    // MARK: Keychain and known hosts

    private var suite = ""
    private var defaults: UserDefaults!
    private var saved: [DirectDatabase] = []

    override func setUp() {
        suite = "ssh-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        for d in saved { Keychain.delete(d.keychainAccount); Keychain.delete(d.sshKeychainAccount) }
        defaults.removePersistentDomain(forName: suite)
    }

    func testSSHPasswordGoesToTheKeychainAndIsRemovedWithTheDatabaseOrWhenSSHIsSwitchedOff() {
        let s = Settings(defaults: defaults)
        var d = DirectDatabase(); d.name = "n"; d.host = "h"; d.ssh.enabled = true; d.ssh.username = "ops"
        saved.append(d)
        s.save(d, password: "dbpw", sshPassword: "sshpw")
        XCTAssertEqual(s.sshPassword(for: d), "sshpw")
        XCTAssertEqual(s.password(for: d), "dbpw", "the two passwords are kept apart")
        d.ssh.enabled = false
        s.save(d, password: "dbpw", sshPassword: "sshpw")
        XCTAssertEqual(s.sshPassword(for: d), "", "switching SSH off forgets the password")
        d.ssh.enabled = true
        s.save(d, password: "dbpw", sshPassword: "again")
        s.delete(d)
        XCTAssertEqual(s.sshPassword(for: d), "", "deleting the database forgets it too")
    }

    func testHostKeysAreRememberedPerHostAndPortAndCanBeForgotten() {
        let s = Settings(defaults: defaults)
        XCTAssertNil(s.trustedFingerprint(host: "Db1", port: 22))
        s.trustHostKey(host: "Db1", port: 22, fingerprint: "SHA256:aaa")
        XCTAssertEqual(Settings(defaults: defaults).trustedFingerprint(host: "db1", port: 22), "SHA256:aaa", "kept, and host names are case-insensitive")
        XCTAssertNil(s.trustedFingerprint(host: "db1", port: 2222), "another port is another server")
        s.forgetHostKey(host: "db1", port: 22)
        XCTAssertNil(s.trustedFingerprint(host: "db1", port: 22))
    }

    func testHostKeyVerdict() {
        XCTAssertEqual(SSHHostKeys.verdict(stored: nil, presented: "SHA256:a"), .firstUse)
        XCTAssertEqual(SSHHostKeys.verdict(stored: "SHA256:a", presented: "SHA256:a"), .trusted)
        XCTAssertEqual(SSHHostKeys.verdict(stored: "SHA256:a", presented: "SHA256:b"), .changed(old: "SHA256:a"))
    }

    func testFingerprintMatchesOpenSSHsForAKnownKey() {
        // The expected value was computed independently: base64-decode the key, SHA-256 it, base64 without padding.
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ3JV0kc0dQvM3k0NU0bS4a6k1lq8mD0mOk6w4Z2m7fB test"
        let fp = SSHHostKeys.fingerprint(openSSHPublicKey: line)
        XCTAssertEqual(fp, "SHA256:rTotVZ0lVR4rbZYZMXLBaECV/CrUJLP9Ot5DkuckWgY")
        XCTAssertFalse(fp?.contains("=") ?? true, "OpenSSH shows the base64 without padding")
        XCTAssertNil(SSHHostKeys.fingerprint(openSSHPublicKey: "garbage"))
        XCTAssertNil(SSHHostKeys.fingerprint(openSSHPublicKey: "ssh-ed25519 !!!notbase64"))
    }

    // MARK: against a real OpenSSH server

    private let env = ProcessInfo.processInfo.environment

    private func server() throws -> (SSHTarget, String) {
        guard let host = env["SSH_HOST"], let port = Int(env["SSH_PORT"] ?? ""), let user = env["SSH_USER"],
              let pw = env["SSH_PASSWORD"], let fp = env["SSH_FINGERPRINT"] else { throw XCTSkip("SSH_* not set") }
        return (SSHTarget(host: host, port: port, username: user, password: pw), fp)
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock(); private var data: [UInt8] = []
        func add(_ b: [UInt8]) { lock.lock(); data += b; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }

    private func waitFor(_ c: Collector, _ needle: String, seconds: Double = 8) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if c.text.contains(needle) { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
        return c.text.contains(needle)
    }

    func testRealServerLoginRunsACommandAndShowsTheServersKey() async throws {
        let (target, fingerprint) = try server()
        let out = Collector()
        let seen = Collector()
        let conn = try await SSHConnection.open(target, command: "echo hello-$((6*7))",
            trust: { fp in seen.add(Array(fp.utf8)); return .accept }, onOutput: { out.add($0) }, onClose: { _ in })
        let got = await waitFor(out, "hello-42")
        conn.close()
        XCTAssertTrue(got, "output was: \(out.text)")
        XCTAssertEqual(seen.text, fingerprint, "the fingerprint must equal what ssh-keygen shows for the server's key")
    }

    func testRealServerInteractiveShellEchoesWhatIsTypedAndResizes() async throws {
        let (target, _) = try server()
        let out = Collector()
        let conn = try await SSHConnection.open(target, cols: 100, rows: 30, trust: { _ in .accept }, onOutput: { out.add($0) }, onClose: { _ in })
        conn.send(Array("stty size; echo done-$((1+1))\n".utf8))
        let ok1 = await waitFor(out, "30 100")
        let ok2 = await waitFor(out, "done-2")
        conn.resize(cols: 60, rows: 20)
        try await Task.sleep(nanoseconds: 300_000_000)
        conn.send(Array("stty size\n".utf8))
        let ok3 = await waitFor(out, "20 60")
        conn.close()
        XCTAssertTrue(ok1 && ok2, "shell output: \(out.text)")
        XCTAssertTrue(ok3, "window change did not reach the server: \(out.text)")
    }

    func testRealServerWrongPasswordIsRefusedWithAClearError() async throws {
        var (target, _) = try server()
        target.password = "definitely-wrong"
        do {
            _ = try await SSHConnection.open(target, trust: { _ in .accept }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must not log in")
        } catch {
            XCTAssertEqual(error as? SSHError, .authFailed, "\(error)")
        }
    }

    func testRealServerRejectedKeyStopsBeforeAnyPasswordIsSent() async throws {
        let (target, _) = try server()
        do {
            _ = try await SSHConnection.open(target, trust: { _ in .reject }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must not connect")
        } catch {
            XCTAssertEqual(error as? SSHError, .hostKeyRejected, "\(error)")
        }
    }

    func testRealServerChangedKeyIsRefusedWithTheWarning() async throws {
        let (target, fingerprint) = try server()
        do {
            _ = try await SSHConnection.open(target, trust: { _ in .changed(old: "SHA256:old") }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must not connect")
        } catch let e as SSHError {
            XCTAssertEqual(e, .hostKeyChanged(old: "SHA256:old", new: fingerprint))
            XCTAssertTrue(e.localizedDescription.hasPrefix("WARNING"))
        }
    }

    func testDeadPortGivesAConnectionErrorNotAHang() async throws {
        let started = Date()
        do {
            _ = try await SSHConnection.open(SSHTarget(host: "127.0.0.1", port: 1, username: "u", password: "p"), timeout: 5,
                                             trust: { _ in .accept }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must not connect")
        } catch {
            guard case .connection = error as? SSHError else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
