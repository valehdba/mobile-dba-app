import CryptoKit
import XCTest
@testable import MobileDBA

/// F23: the encrypted export file. The expected key-derivation values were computed with Python's hashlib (an independent implementation).
final class TransferTests: XCTestCase {
    private let pass = "correct horse battery"
    private let cheap = 1_000                         // key-derivation rounds for tests that are not about the cost

    private func db(_ name: String, host: String = "db1.example.com", port: Int = 5432, database: String = "orders", user: String = "app", group: String = "") -> DirectDatabase {
        var d = DirectDatabase(); d.name = name; d.host = host; d.port = port; d.database = database; d.username = user; d.group = group; return d
    }

    private func payload(secrets: Bool = true) -> TransferPayload {
        var a = db("Orders PG", group: "Production"); a.ssh.enabled = true; a.ssh.username = "ops"; a.ssh.useKey = false
        var b = db("Billing", host: "db2.example.com", group: "Staging"); b.ssh.enabled = true; b.ssh.username = "ops"; b.ssh.useKey = true
        let c = db("Plain", host: "db3.example.com")
        return Transfer.payload(databases: [a, b, c], groupOrder: ["Staging", "Production"], includeSecrets: secrets) { d in
            (password: "pw-\(d.name)", ssh: "ssh-\(d.name)", key: "KEY-\(d.name)")
        }
    }

    // MARK: key derivation

    func testKeyDerivationMatchesTheStandardTestVectors() {
        let rfc = Transfer.pbkdf2("passwd", salt: Data("salt".utf8), rounds: 1, length: 64).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(rfc, "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783", "RFC 7914 PBKDF2-HMAC-SHA-256 vector")
        let k = Transfer.pbkdf2("correct horse battery", salt: Data("0123456789abcdef".utf8), rounds: 1_000, length: 32).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(k, "05500b18c982fcaffc10b12b739560271c8f140a40ac8651090b2a8c4819589e")
    }

    func testTheSameTypedTextGivesTheSameKeyOnAnyPhone() throws {
        let decomposed = "U\u{308}ni\u{308} pass \u{2713} 12345"           // Ü and ï typed as letter + accent
        let precomposed = "\u{DC}n\u{EF} pass \u{2713} 12345"
        let salt = Data((0 ..< 16).map { UInt8($0) })
        let a = try XCTUnwrap(Transfer.deriveKey(passphrase: decomposed, salt: salt, rounds: 600_000))
        let b = try XCTUnwrap(Transfer.deriveKey(passphrase: precomposed, salt: salt, rounds: 600_000))
        XCTAssertEqual(a.withUnsafeBytes { Data($0) }, b.withUnsafeBytes { Data($0) })
        XCTAssertEqual(a.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined(), "afc1cb28a1e2a2d3d4f0d0d277322e091d40d414705db7404e9ac55224cb52f1", "the default 600,000 rounds, against Python")
    }

    func testTheDefaultCostIsTheCurrentRecommendation() {
        XCTAssertGreaterThanOrEqual(Transfer.defaultRounds, 600_000)
        XCTAssertGreaterThanOrEqual(Transfer.minRounds, 100_000)
    }

    // MARK: sealing and opening

    func testAFileOpensWithTheRightPassphraseAndHoldsWhatWasPut() throws {
        let p = payload()
        let file = try Transfer.seal(p, passphrase: pass, rounds: cheap)
        let back = try Transfer.open(file, passphrase: pass, minimumRounds: cheap)
        XCTAssertEqual(back.entries.map(\.database.name), ["Orders PG", "Billing", "Plain"])
        XCTAssertEqual(back.entries[0].password, "pw-Orders PG"); XCTAssertEqual(back.entries[0].sshPassword, "ssh-Orders PG"); XCTAssertNil(back.entries[0].sshKey)
        XCTAssertEqual(back.entries[1].sshKey, "KEY-Billing"); XCTAssertNil(back.entries[1].sshPassword)
        XCTAssertEqual(back.groupOrder, ["Staging", "Production"]); XCTAssertTrue(back.includesSecrets)
    }

    func testTheWrongPassphraseOpensNothing() throws {
        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        for wrong in ["correct horse batterY", "", "correct horse battery ", "something else entirely"] {
            XCTAssertThrowsError(try Transfer.open(file, passphrase: wrong, minimumRounds: cheap)) { XCTAssertEqual($0 as? TransferError, .wrongPassphraseOrDamaged, wrong) }
        }
    }

    func testNothingSecretOrIdentifyingIsReadableInTheFile() throws {
        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        let text = String(decoding: file, as: UTF8.self)
        // only strings long enough that they cannot appear in random base64 by chance (a 3-letter word does, about once in 200 files)
        for visible in ["Orders PG", "Billing", "db1.example.com", "pw-Orders", "ssh-Orders", "KEY-Billing", "Production", "correct horse"] {
            XCTAssertFalse(text.contains(visible), "\(visible) must not be readable")
        }
        XCTAssertTrue(text.contains("mobiledba-export"))
    }

    func testEveryExportIsDifferentEvenForTheSameInput() throws {
        let a = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        let b = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        XCTAssertNotEqual(a, b, "a fresh salt and nonce each time")
        let ea = try JSONDecoder().decode(Transfer.Envelope.self, from: a), eb = try JSONDecoder().decode(Transfer.Envelope.self, from: b)
        XCTAssertNotEqual(ea.salt, eb.salt); XCTAssertNotEqual(ea.nonce, eb.nonce)
    }

    private func tampered(_ file: Data, _ change: (inout Transfer.Envelope) -> Void) throws -> Data {
        var env = try JSONDecoder().decode(Transfer.Envelope.self, from: file)
        change(&env)
        return try JSONEncoder().encode(env)
    }

    func testAChangedFileIsRefusedNotHalfRead() throws {
        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        func flip(_ b64: String) -> String { var d = Data(base64Encoded: b64)!; d[0] ^= 1; return d.base64EncodedString() }
        let cases: [(String, (inout Transfer.Envelope) -> Void)] = [
            ("ciphertext", { $0.data = flip($0.data) }), ("tag", { $0.tag = flip($0.tag) }), ("nonce", { $0.nonce = flip($0.nonce) }),
            ("salt", { $0.salt = flip($0.salt) }), ("rounds", { $0.rounds += 1 }),
        ]
        for (what, change) in cases {
            XCTAssertThrowsError(try Transfer.open(try tampered(file, change), passphrase: pass, minimumRounds: cheap), what) {
                XCTAssertEqual($0 as? TransferError, .wrongPassphraseOrDamaged, what)
            }
        }
    }

    func testAFileCannotMakeTheAppDoTooLittleOrTooMuchWork() throws {
        let weak = try Transfer.seal(payload(), passphrase: pass, rounds: 10)
        XCTAssertThrowsError(try Transfer.open(weak, passphrase: pass)) { XCTAssertEqual($0 as? TransferError, .unsafeKeyDerivation) }
        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        let heavy = try tampered(file) { $0.rounds = 2_000_000_000 }
        XCTAssertThrowsError(try Transfer.open(heavy, passphrase: pass, minimumRounds: cheap)) { XCTAssertEqual($0 as? TransferError, .unsafeKeyDerivation) }
        let other = try tampered(file) { $0.kdf = "md5" }
        XCTAssertThrowsError(try Transfer.open(other, passphrase: pass, minimumRounds: cheap)) { XCTAssertEqual($0 as? TransferError, .unsafeKeyDerivation) }
    }

    func testFilesThatAreNotExportsOrAreTooNewOrTooBigAreRefusedWithAReason() throws {
        XCTAssertThrowsError(try Transfer.open(Data("hello".utf8), passphrase: pass)) { XCTAssertEqual($0 as? TransferError, .notAnExport) }
        XCTAssertThrowsError(try Transfer.open(Data("{\"format\":\"other\"}".utf8), passphrase: pass)) { XCTAssertEqual($0 as? TransferError, .notAnExport) }
        XCTAssertThrowsError(try Transfer.open(Data(count: Transfer.maxFileBytes + 1), passphrase: pass)) { XCTAssertEqual($0 as? TransferError, .tooLarge) }
        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        let future = try tampered(file) { $0.version = 2 }
        XCTAssertThrowsError(try Transfer.open(future, passphrase: pass, minimumRounds: cheap)) {
            XCTAssertEqual($0 as? TransferError, .unsupportedVersion(2)); XCTAssertTrue($0.localizedDescription.contains("newer version"))
        }
        let badSalt = try tampered(file) { $0.salt = "AAAA" }
        XCTAssertThrowsError(try Transfer.open(badSalt, passphrase: pass, minimumRounds: cheap)) { XCTAssertEqual($0 as? TransferError, .notAnExport) }
    }

    func testAWeakPassphraseIsRefusedBeforeAnythingIsWritten() {
        for weak in ["short", "aaaaaaaaaaaa", "password123", "1234567890", "MobileDBA-2024"] {
            XCTAssertThrowsError(try Transfer.seal(payload(), passphrase: weak, rounds: cheap), weak) { XCTAssertTrue($0 is TransferError) }
        }
        XCTAssertNil(Transfer.passphraseProblem("tr0ub4dor&3 horse"))
        XCTAssertNil(Transfer.passphraseProblem("correct horse battery"))
    }

    // MARK: what goes in

    func testPasswordsAndKeysAreLeftOutUnlessChosen() {
        let p = payload(secrets: false)
        XCTAssertFalse(p.includesSecrets)
        for e in p.entries { XCTAssertNil(e.password); XCTAssertNil(e.sshPassword); XCTAssertNil(e.sshKey) }
        let full = payload(secrets: true)
        XCTAssertEqual(full.entries[2].password, "pw-Plain"); XCTAssertNil(full.entries[2].sshPassword, "no SSH set up: no SSH secret")
    }

    func testTheFileNameCarriesOnlyTheDate() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(Transfer.fileName(now: Date(timeIntervalSince1970: 1_700_000_000), calendar: c), "MobileDBA-2023-11-14.mobiledba")
    }

    // MARK: what comes out (a file from outside is untrusted)

    func testPlanGivesNewIdentitiesAndSkipsWhatIsAlreadyHere() throws {
        let here = db("Mine", host: "DB1.example.com")                      // the same address and user as "Orders PG", different case
        var p = payload(); let originalID = p.entries[0].database.id
        let plan = try Transfer.plan(p, existing: [here])
        XCTAssertEqual(plan.alreadyHere, ["Orders PG"])
        XCTAssertEqual(plan.toAdd.map(\.database.name), ["Billing", "Plain"])
        XCTAssertNotEqual(plan.toAdd[0].database.id, p.entries[1].database.id, "a new identity: it can never overwrite something here")
        XCTAssertNotEqual(plan.toAdd[0].database.id, originalID)
        XCTAssertEqual(Set(plan.toAdd.map(\.database.id)).count, 2)
        p.entries.append(p.entries[2])            // the same database twice in the file
        XCTAssertEqual(try Transfer.plan(p, existing: []).toAdd.count, 3, "the duplicate inside the file is skipped")
        XCTAssertEqual(try Transfer.plan(p, existing: []).alreadyHere, ["Plain"])
    }

    func testPlanRefusesInvalidEntriesWithAReasonAndKeepsTheGoodOnes() throws {
        var p = TransferPayload(includesSecrets: false)
        p.entries = [
            .init(database: db("ok")), .init(database: db("no host", host: "  ")), .init(database: db("bad port", port: 70_000)),
            .init(database: db("port zero", port: 0)), .init(database: db("no db", database: "")), .init(database: db("no user", user: "")),
            .init(database: db("long host", host: String(repeating: "h", count: 300))),
        ]
        var badSSH = db("bad ssh"); badSSH.ssh.enabled = true; badSSH.ssh.port = 0; p.entries.append(.init(database: badSSH))
        let plan = try Transfer.plan(p, existing: [])
        XCTAssertEqual(plan.toAdd.map(\.database.name), ["ok"])
        XCTAssertEqual(plan.problems.count, 7)
        XCTAssertTrue(plan.problems.contains { $0.contains("no host") && $0.contains("host") })
        XCTAssertTrue(plan.problems.contains { $0.contains("SSH port") })
    }

    func testPlanTidiesFieldsAndCapsSizes() throws {
        var d = db("  A\nname\nwith lines  ", group: "  prod   env  "); d.username = "  app  "
        var p = TransferPayload(includesSecrets: true)
        p.groupOrder = ["  Prod  Env ", "", String(repeating: "g", count: 100)]
        p.entries = [.init(database: d, password: String(repeating: "x", count: 10_000), sshPassword: nil, sshKey: String(repeating: "k", count: 50_000))]
        let plan = try Transfer.plan(p, existing: [])
        let e = try XCTUnwrap(plan.toAdd.first)
        XCTAssertEqual(e.database.name, "A name with lines"); XCTAssertEqual(e.database.group, "prod env"); XCTAssertEqual(e.database.username, "app")
        XCTAssertEqual(e.password?.count, 4096); XCTAssertEqual(e.sshKey?.count, 20_000)
        XCTAssertEqual(plan.groupOrder.first, "Prod Env"); XCTAssertFalse(plan.groupOrder.contains(""))
        XCTAssertLessThanOrEqual(plan.groupOrder.last?.count ?? 0, DatabaseGrouping.maxLength)
        var anon = db(""); anon.host = "10.0.0.5"
        p.entries = [.init(database: anon)]
        XCTAssertEqual(try Transfer.plan(p, existing: []).toAdd.first?.database.name, "10.0.0.5", "no name: the host")
    }

    func testPlanRefusesTooManyEntriesAndForeignOrNewerFiles() {
        var p = TransferPayload(includesSecrets: false)
        p.entries = (0 ... Transfer.maxEntries).map { .init(database: db("d\($0)", host: "h\($0)")) }
        XCTAssertThrowsError(try Transfer.plan(p, existing: [])) { XCTAssertTrue($0.localizedDescription.contains("more than")) }
        var other = TransferPayload(); other.app = "SomethingElse"
        XCTAssertThrowsError(try Transfer.plan(other, existing: [])) { XCTAssertEqual($0 as? TransferError, .notAnExport) }
        var newer = TransferPayload(); newer.version = 9
        XCTAssertThrowsError(try Transfer.plan(newer, existing: [])) { XCTAssertEqual($0 as? TransferError, .unsupportedVersion(9)) }
    }

    // MARK: applying

    @MainActor func testImportingSavesTheDatabasesTheirSecretsAndTheGroups() throws {
        let suite = "transfer-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        var existing = db("Existing", host: "other.example.com", group: "production"); existing.id = UUID()
        s.save(existing, password: "x")
        defer { for db in s.databases { s.delete(db) } }

        let file = try Transfer.seal(payload(), passphrase: pass, rounds: cheap)
        let plan = try Transfer.plan(try Transfer.open(file, passphrase: pass, minimumRounds: cheap), existing: s.databases)
        XCTAssertEqual(s.apply(plan), 3)
        XCTAssertEqual(s.databases.count, 4)
        let orders = try XCTUnwrap(s.databases.first { $0.name == "Orders PG" })
        XCTAssertEqual(s.password(for: orders), "pw-Orders PG"); XCTAssertEqual(s.sshPassword(for: orders), "ssh-Orders PG")
        XCTAssertEqual(orders.group, "production", "an imported group that matches an existing one (any case) takes the existing spelling")
        let billing = try XCTUnwrap(s.databases.first { $0.name == "Billing" })
        XCTAssertEqual(s.sshKey(for: billing), "KEY-Billing"); XCTAssertEqual(s.sshPassword(for: billing), "")
        XCTAssertTrue(s.groupNames.contains("Staging"))
        // importing the same file again adds nothing
        let again = try Transfer.plan(try Transfer.open(file, passphrase: pass, minimumRounds: cheap), existing: s.databases)
        XCTAssertEqual(again.toAdd.count, 0); XCTAssertEqual(again.alreadyHere.count, 3)
    }

    @MainActor func testImportingWithoutPasswordsLeavesThemEmptyForTheUserToEnter() throws {
        let suite = "transfer-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        defer { for db in s.databases { s.delete(db) } }
        let file = try Transfer.seal(payload(secrets: false), passphrase: pass, rounds: cheap)
        let plan = try Transfer.plan(try Transfer.open(file, passphrase: pass, minimumRounds: cheap), existing: [])
        XCTAssertFalse(plan.includesSecrets)
        s.apply(plan)
        XCTAssertEqual(s.databases.count, 3)
        for db in s.databases { XCTAssertEqual(s.password(for: db), ""); XCTAssertEqual(s.sshPassword(for: db), ""); XCTAssertEqual(s.sshKey(for: db), "") }
    }
}
