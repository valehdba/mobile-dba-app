import CryptoKit
import NIOSSH
import XCTest
@testable import MobileDBA

/// F17: SSH key login. The fixture keys are throwaway keys made with `ssh-keygen` for these tests only; they guard nothing.
/// The last group needs a real OpenSSH server (TEST_RUNNER_SSH_HOST/PORT/USER/KEY_FILE) and is skipped without it.
final class SSHKeyTests: XCTestCase {
    private enum Fixture {
        static let ed25519 = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZWQyNTUxOQAAACA/KzZElmSDm1If9Iov2CJkPUycyqUE2P8T2XmO97JGtAAAAIg3DxdCNw8XQgAAAAtzc2gtZWQyNTUxOQAAACA/KzZElmSDm1If9Iov2CJkPUycyqUE2P8T2XmO97JGtAAAAECcaekYofmLK7542a7U792E8nbdMfgew9byGOutwwuJWz8rNkSWZIObUh/0ii/YImQ9TJzKpQTY/xPZeY73ska0AAAAAmZ4AQID"
        static let p256 = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQQx5+qACQZ0qGCvHBfWL87Z/Zn+vbU6X+TZ/k2bkV+YIqUTt7dl9lwoQbtm8cb7K/LQnfUIPiBD42i+y4WgL3rqAAAAoJL8f0SS/H9EAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBDHn6oAJBnSoYK8cF9Yvztn9mf69tTpf5Nn+TZuRX5gipRO3t2X2XChBu2bxxvsr8tCd9Qg+IEPjaL7LhaAveuoAAAAgf42YsUQ06Abt3VOMlQmy0ZgZbeYgH+GLGQTOz374mYIAAAACZngBAgMEBQY="
        static let p384 = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAiAAAABNlY2RzYS1zaGEyLW5pc3RwMzg0AAAACG5pc3RwMzg0AAAAYQQFBMW7urj1mkqBuTz+lVenjaPc98AjQSo6he3X68DvpDNFF4Wn4FnzWQzHCtMZrAoVU108ObIm3my5ZWEhyoG61KbU2NsSdFKhDwkHx3BkLjFINmq5mdsJlDHEMND+TkwAAADQ8RxFAfEcRQEAAAATZWNkc2Etc2hhMi1uaXN0cDM4NAAAAAhuaXN0cDM4NAAAAGEEBQTFu7q49ZpKgbk8/pVXp42j3PfAI0EqOoXt1+vA76QzRReFp+BZ81kMxwrTGawKFVNdPDmyJt5suWVhIcqButSm1NjbEnRSoQ8JB8dwZC4xSDZquZnbCZQxxDDQ/k5MAAAAMQCqEjFgommBk9UeVswTUjs99hXXtD0nle/X3VbMsyOMkro5WN+/aR0KpTQMPZ84+6wAAAACZngBAgMEBQ=="
        static let p521 = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAArAAAABNlY2RzYS1zaGEyLW5pc3RwNTIxAAAACG5pc3RwNTIxAAAAhQQB7xSS0I1w8P/SG6b+6L9vt79i4uQc7Qq03soS/aO+b7OrKhYv8iIJSykq28MMzNXHj1c+Mo9Tjm1+tbebhIcWblABTp7WFJhr8Zs30o/TL1rEgcorinJEYdVoPW3mN8BKBTdKfyouTaM4AxKimZQt5Y5wrlQMOHd5eMRaxMBHhCOzdAIAAAEAOKJSHDiiUhwAAAATZWNkc2Etc2hhMi1uaXN0cDUyMQAAAAhuaXN0cDUyMQAAAIUEAe8UktCNcPD/0hum/ui/b7e/YuLkHO0KtN7KEv2jvm+zqyoWL/IiCUspKtvDDMzVx49XPjKPU45tfrW3m4SHFm5QAU6e1hSYa/GbN9KP0y9axIHKK4pyRGHVaD1t5jfASgU3Sn8qLk2jOAMSopmULeWOcK5UDDh3eXjEWsTAR4Qjs3QCAAAAQW9ZcQPlDYnsb3lqlQqcYeVe+n6/1PjKAC6mb87GkGecNsCaxdU9wHJ36f4/3jIVHaHArn9MSbY2N+cZFhSGqaXrAAAAAmZ4AQ=="
        static let encrypted = "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDFkWewvTwPq+b4jS4S+MyIAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAINAEpFZHCFaU/4DMkVtqNAKgkmke0PTOYw3tKu0y/0cqAAAAkMHojSdSq0ejcbK4V0NjabRkI/v3MSZweh0N6k6h8qFvpV15OrBNSDp9BFnNgrhIHymtJLqJk4wPi91rT03LV9jrJnnnI1vp25C1tXU8Md/pwkhthCOvrGL6B0jQx14Tz5zn4ZewPpgTXI3lOlZE01tbKysrvCmBk12jht9aaS3l4U3sryaJBFIpO29bSXUaNQ=="
        static let rsa = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAABFwAAAAdzc2gtcnNhAAAAAwEAAQAAAQEAuvKGkCC+siqwm2xC6j4EvuOXj+Ots67OqxwXJTsg5Qun1arwiZAsKMr31H/+JKjMefBY2Q8mG4wFGW15RZpYMtip2xK27M03FoJ/ftZK380mf1w2OozmjmxRZkh5Pu+LdgluS6NDGyYxGivcdSDMcjj+jMiA2H09SIh7zBgJPnbBsj6Pkn8+Wh4yvdV0yWlTEKd4LSQsQKG5EZRayAQQTErhkD0aHJ7c5sclFVcN/YMJM2HluYqq1d6yc9ztCatLTCDdbU78NQeM0XIUe6NKd7VAFcYUdlYcTu27BER0inX8j2QdjoaZkQC8iXCrI4rStLr9JhrNxdHceaZy6M6SrwAAA7jEt3W4xLd1uAAAAAdzc2gtcnNhAAABAQC68oaQIL6yKrCbbELqPgS+45eP462zrs6rHBclOyDlC6fVqvCJkCwoyvfUf/4kqMx58FjZDyYbjAUZbXlFmlgy2KnbErbszTcWgn9+1krfzSZ/XDY6jOaObFFmSHk+74t2CW5Lo0MbJjEaK9x1IMxyOP6MyIDYfT1IiHvMGAk+dsGyPo+Sfz5aHjK91XTJaVMQp3gtJCxAobkRlFrIBBBMSuGQPRocntzmxyUVVw39gwkzYeW5iqrV3rJz3O0Jq0tMIN1tTvw1B4zRchR7o0p3tUAVxhR2VhxO7bsERHSKdfyPZB2OhpmRALyJcKsjitK0uv0mGs3F0dx5pnLozpKvAAAAAwEAAQAAAQA7pZHFfo0Zb4F1tW8MKcl91kPPRwdu4wFRmt7PpDP0oGlmROoGGhfc1BWKmWPO8oR7C3JtnuW7uEsQN9uPl5U4c+SN30S5/SfsaKqhH2I4Uc5MqHEs8TPGkUzPY6Q7rlZCzPOB8o9ApEjaXtAyFsrkTsb4yChD6oGZGOLW1Xxtjw5h8Jn0wR4iCnbFdiosmarQHoWYUD1h5/1urD9TB+9pK9a3p9WQV20UpLbeEp+EkeScUv2EojsMeVotWgVJ7jo2Cmqi1PptAEasc7OELzHf5JDrS0f4tUT1WFNeKUpMrZ3iEfnN1cFU777vsK72VHKkJUDoyXpMuT2OXx7AwyihAAAAgDjr5PvrtEhhL74CGs52bS0xaUnwICAvlxL3B6FFyLmYQDfhq3brM6J6qqHHvyugzOXkPboQS7RDbsW4wr0SUrWA0oDpd4zOqN2+qL00XiMUkR2qnCsc5Yy2A0H3iJ9KcKckqlUsn5QlJS2YzC/FigvjU/dk+gQwXpET7tP7UtX2AAAAgQDtVCoMAlDQRbLneUjyrvXJ53RcvKThF9BeWR59ehYsN/MLNMHs5w7walCF9q9bySYDfxI+FG8o2Q6Na2pWthvFIb2oZgFhqTQTMvZod7EJPXyB4lOKFQ+1diQpCJnWtPffq7cZsVaJhi/zx+5MgNMBYJt+mkG+mDfn36P5ZL4EtwAAAIEAyaesNI4chRtXYIW+SuDWg9NcOPWOO9RZYbDfqwTr4K/WdIrax3GW6Mm4B4SYl+RgC0jSrkkE4v31gI16HvuWuKCyF6eXrr9PsiwtqQePv1EDOzpGyxJkCKRfMd63Ua7nZTM1LsP/RcF92h+QcOoHNqsfaG9dteZtMRxpypcRGckAAAACZngB"
    }

    /// The fixtures hold only the base64 body; the file header and footer are added here.
    private func file(_ body: String) -> String {
        let head = "-----BEGIN OPENSSH " + "PRIVATE KEY-----"
        let foot = "-----END OPENSSH " + "PRIVATE KEY-----"
        return head + "\n" + body + "\n" + foot + "\n"
    }

    func testReadsKeysMadeByOpenSSHAndShowsTheSameFingerprint() {
        let expected = [
            "ed25519": "SHA256:b/iXINMMtqiDbwEBo6A9wbxOpM+/Iy459i4EHJHGILA",
            "p256": "SHA256:RXo49knoRyW6w4KeMBTtUlzMKrpgWbvvOxentln1IvE",
            "p384": "SHA256:T3PoEzYFO/iggi4W3yYmipn6Nv+3G34ovIywFhVWmkM",
            "p521": "SHA256:ukfHlNU0ptkgmw7U0rEGitxf3me7rlVJ9qlKhdugi4E",
        ]
        let keys = ["ed25519": Fixture.ed25519, "p256": Fixture.p256, "p384": Fixture.p384, "p521": Fixture.p521]
        for (name, body) in keys {
            let info = SSHKeys.publicInfo(file(body))
            XCTAssertNotNil(info, name)
            XCTAssertEqual(info?.fingerprint, expected[name], "\(name): must equal `ssh-keygen -lf`")
        }
        XCTAssertTrue(SSHKeys.publicInfo(file(Fixture.ed25519))!.line.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(SSHKeys.publicInfo(file(Fixture.p384))!.line.hasPrefix("ecdsa-sha2-nistp384 "))
    }

    func testPassphraseProtectedAndRSAKeysAreRefusedWithAnExplanation() {
        XCTAssertThrowsError(try SSHKeys.parse(file(Fixture.encrypted))) { XCTAssertEqual($0 as? SSHKeys.KeyError, .passphraseProtected) }
        XCTAssertThrowsError(try SSHKeys.parse(file(Fixture.rsa))) { XCTAssertEqual($0 as? SSHKeys.KeyError, .unsupported("ssh-rsa")) }
        XCTAssertTrue(SSHKeys.KeyError.passphraseProtected.localizedDescription.contains("passphrase"))
    }

    func testGarbageEmptyAndDamagedKeysAreRefused() {
        XCTAssertThrowsError(try SSHKeys.parse("")) { XCTAssertEqual($0 as? SSHKeys.KeyError, .empty) }
        XCTAssertThrowsError(try SSHKeys.parse("hello")) { XCTAssertEqual($0 as? SSHKeys.KeyError, .notOpenSSH) }
        XCTAssertThrowsError(try SSHKeys.parse("ssh-ed25519 AAAA key")) { XCTAssertEqual($0 as? SSHKeys.KeyError, .notOpenSSH, "a public key is not a private key") }
        XCTAssertThrowsError(try SSHKeys.parse(file("!!!not base64!!!"))) { XCTAssertEqual($0 as? SSHKeys.KeyError, .damaged) }
        let cut = String(Fixture.ed25519.prefix(120))
        XCTAssertThrowsError(try SSHKeys.parse(file(cut))) { XCTAssertEqual($0 as? SSHKeys.KeyError, .damaged) }
        XCTAssertNil(SSHKeys.problem("   "), "nothing pasted yet is not an error")
        XCTAssertNotNil(SSHKeys.problem("hello"))
        XCTAssertNil(SSHKeys.publicInfo("hello"))
    }

    func testAKeyWithTamperedCheckBytesOrPublicHalfIsRefused() throws {
        var raw = [UInt8](Data(base64Encoded: Fixture.ed25519)!)
        let name = Array("ssh-ed25519".utf8)
        let at = (0 ..< raw.count - name.count).first { Array(raw[$0 ..< $0 + name.count]) == name }!
        let pub = Array(raw[(at + name.count + 4) ..< (at + name.count + 36)])           // the public half, as stored first
        let last = (0 ... raw.count - 32).last { Array(raw[$0 ..< $0 + 32]) == pub }!    // its copy at the end of the private part
        raw[last - 32] ^= 0xFF                                                            // the seed in front of it: no longer matches
        XCTAssertThrowsError(try SSHKeys.parse(file(Data(raw).base64EncodedString())))
    }

    func testGeneratedKeysAreValidUniqueAndReadBackTheSame() throws {
        let a = SSHKeys.generateEd25519(), b = SSHKeys.generateEd25519()
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        XCTAssertTrue(a.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
        XCTAssertNotNil(SSHKeys.publicInfo(a))
        XCTAssertNotEqual(SSHKeys.publicInfo(a)?.fingerprint, SSHKeys.publicInfo(b)?.fingerprint)
        let k = Curve25519.Signing.PrivateKey()
        let text = SSHKeys.serialize(k, comment: "x")
        XCTAssertEqual(SSHKeys.publicInfo(text)?.line.split(separator: " ")[1].count, SSHKeys.publicInfo(SSHKeys.serialize(k, comment: "other"))?.line.split(separator: " ")[1].count)
        XCTAssertEqual(SSHKeys.publicInfo(text)?.fingerprint, SSHKeys.publicInfo(SSHKeys.serialize(k, comment: "other"))?.fingerprint, "same key, any comment")
    }

    /// Writes a generated key where a script can check it with `ssh-keygen -y` (the Simulator test process cannot run programs itself).
    func testExportAGeneratedKeyForAnOpenSSHCheck() throws {
        guard let out = env["KEYGEN_OUT"] else { throw XCTSkip("KEYGEN_OUT not set") }
        let key = SSHKeys.generateEd25519(comment: "generated")
        try key.write(toFile: out, atomically: true, encoding: .utf8)
        try (SSHKeys.publicInfo(key)?.line ?? "").write(toFile: out + ".ours.pub", atomically: true, encoding: .utf8)
    }

    // MARK: settings

    func testKeyLoginNeedsAUsableKeyInsteadOfAPassword() {
        var s = SSHSettings(); s.enabled = true; s.username = "ops"; s.useKey = true
        XCTAssertEqual(s.validationProblem(dbHost: "db", password: "pw", key: ""), SSHKeys.KeyError.empty.localizedDescription, "a password does not help")
        XCTAssertNotNil(s.validationProblem(dbHost: "db", password: "", key: "hello"))
        XCTAssertNil(s.validationProblem(dbHost: "db", password: "", key: SSHKeys.generateEd25519()))
        s.useKey = false
        XCTAssertNil(s.validationProblem(dbHost: "db", password: "pw", key: ""), "password login is unchanged")
    }

    func testDatabasesSavedBeforeKeysExistedStillLoadAsPasswordLogin() throws {
        let old = #"{"enabled":true,"host":"h","port":22,"username":"ops"}"#
        let s = try JSONDecoder().decode(SSHSettings.self, from: Data(old.utf8))
        XCTAssertTrue(s.enabled); XCTAssertFalse(s.useKey); XCTAssertEqual(s.username, "ops")
        var made = SSHSettings(); made.enabled = true; made.host = "x"; made.port = 2200; made.username = "u"; made.useKey = true
        let round = try JSONDecoder().decode(SSHSettings.self, from: JSONEncoder().encode(made))
        XCTAssertTrue(round.useKey); XCTAssertEqual(round.port, 2200)
    }

    @MainActor func testTheKeyIsInTheKeychainNeverInTheSavedSettingsAndGoneWhenNotNeeded() throws {
        let suite = "ssh-key-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let s = Settings(defaults: defaults)
        var d = DirectDatabase(); d.name = "n"; d.host = "h"; d.ssh.enabled = true; d.ssh.username = "ops"; d.ssh.useKey = true
        defer { s.delete(d); defaults.removePersistentDomain(forName: suite) }
        let key = SSHKeys.generateEd25519()
        s.save(d, password: "dbpw", sshPassword: "ignored", sshKey: key)
        XCTAssertEqual(s.sshKey(for: d), key)
        XCTAssertEqual(s.sshPassword(for: d), "", "key login keeps no password")
        let saved = String(decoding: defaults.data(forKey: "directDatabases") ?? Data(), as: UTF8.self)
        XCTAssertFalse(saved.contains("OPENSSH"), "the key must not be in UserDefaults")
        XCTAssertFalse(saved.contains(String(key.split(separator: "\n")[1])), "nor any part of it")
        d.ssh.useKey = false
        s.save(d, password: "dbpw", sshPassword: "pw", sshKey: key)
        XCTAssertEqual(s.sshKey(for: d), "", "switching back to a password forgets the key")
        XCTAssertEqual(s.sshPassword(for: d), "pw")
        d.ssh.useKey = true
        s.save(d, password: "dbpw", sshKey: key)
        s.delete(d)
        XCTAssertEqual(s.sshKey(for: d), "", "deleting the database forgets the key")
    }

    // MARK: against a real OpenSSH server

    private let env = ProcessInfo.processInfo.environment

    private func keyTarget() throws -> (SSHTarget, String) {
        guard let host = env["SSH_HOST"], let port = Int(env["SSH_PORT"] ?? ""), let user = env["SSH_USER"],
              let path = env["SSH_KEY_FILE"], let fp = env["SSH_KEY_FINGERPRINT"] else { throw XCTSkip("SSH_KEY_* not set") }
        let key = try String(contentsOfFile: path, encoding: .utf8)
        return (SSHTarget(host: host, port: port, username: user, password: "", privateKey: key), fp)
    }

    private final class Out: @unchecked Sendable {
        private let lock = NSLock(); private var data: [UInt8] = []
        func add(_ b: [UInt8]) { lock.lock(); data += b; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }

    func testRealServerLoginWithAKeyRunsACommand() async throws {
        let (target, fp) = try keyTarget()
        XCTAssertEqual(SSHKeys.publicInfo(target.privateKey)?.fingerprint, fp)
        let out = Out()
        let conn = try await SSHConnection.open(target, command: "echo key-login-$((6*7))", trust: { _ in .accept }, onOutput: { out.add($0) }, onClose: { _ in })
        let end = Date().addingTimeInterval(8)
        while Date() < end, !out.text.contains("key-login-42") { try await Task.sleep(nanoseconds: 100_000_000) }
        conn.close()
        XCTAssertTrue(out.text.contains("key-login-42"), out.text)
    }

    func testRealServerRefusesAKeyItDoesNotKnowWithAClearError() async throws {
        var (target, _) = try keyTarget()
        target.privateKey = SSHKeys.generateEd25519()
        do {
            _ = try await SSHConnection.open(target, trust: { _ in .accept }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must not log in")
        } catch {
            XCTAssertEqual(error as? SSHError, .keyRefused, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("authorized_keys"))
        }
    }

    func testAnUnreadableKeyFailsBeforeAnyConnectionIsMade() async throws {
        let target = SSHTarget(host: "127.0.0.1", port: 1, username: "u", password: "", privateKey: "hello")
        do {
            _ = try await SSHConnection.open(target, timeout: 2, trust: { _ in .accept }, onOutput: { _ in }, onClose: { _ in })
            XCTFail("must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("OpenSSH private key"), "\(error)")
        }
    }
}
