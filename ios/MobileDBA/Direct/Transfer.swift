import CommonCrypto
import CryptoKit
import Foundation

// F23: move the saved databases to another phone as ONE encrypted file. The passphrase is typed twice, never stored and never sent;
// the file can be handed over by AirDrop, Files or mail without exposing anything. Passwords and SSH keys are included only if the user
// ticks it. A file from outside is untrusted input: size, version, key-derivation cost, counts and every field are checked before anything is saved.
//
//   envelope (JSON, readable header, nothing secret in it):  format, version, kdf, rounds, salt, nonce, data (ciphertext), tag
//   key      = PBKDF2-HMAC-SHA256(passphrase, salt, 600,000 rounds) -> 32 bytes
//   payload  = AES-256-GCM(JSON of the databases), the header (format|version|kdf|rounds|salt) is authenticated, so changing it breaks the file

enum TransferError: LocalizedError, Equatable {
    case weakPassphrase(String)
    case tooLarge
    case notAnExport
    case unsupportedVersion(Int)
    case unsafeKeyDerivation
    case wrongPassphraseOrDamaged
    case invalidContent(String)

    var errorDescription: String? {
        switch self {
        case let .weakPassphrase(why): return why
        case .tooLarge: return "This file is too large to be a MobileDBA export."
        case .notAnExport: return "This is not a MobileDBA export file."
        case let .unsupportedVersion(v): return "This file was made by a newer version of MobileDBA (format \(v)). Update the app on this phone and try again."
        case .unsafeKeyDerivation: return "The file asks for a key derivation setting this app does not accept (too weak or too heavy), so it was not opened."
        case .wrongPassphraseOrDamaged: return "Wrong passphrase, or the file is damaged or was changed. Nothing was imported."
        case let .invalidContent(why): return "The file opened but its content is not valid: \(why) Nothing was imported."
        }
    }
}

struct TransferPayload: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var database: DirectDatabase
        var password: String?
        var sshPassword: String?
        var sshKey: String?
    }
    var app = "MobileDBA"
    var version = 1
    var createdAt = Date()
    var includesSecrets = false
    var groupOrder: [String] = []
    var entries: [Entry] = []
}

enum Transfer {
    static let format = "mobiledba-export"
    static let version = 1
    static let kdfName = "pbkdf2-hmac-sha256"
    static let defaultRounds = 600_000
    static let minRounds = 100_000, maxRounds = 5_000_000
    static let maxFileBytes = 2_000_000
    static let maxEntries = 200
    static let minPassphraseLength = 10
    static let fileExtension = "mobiledba"

    // MARK: passphrase

    /// Why a passphrase is too weak for protecting passwords, or nil. Length and variety, not a score: the file can be copied and attacked offline.
    static func passphraseProblem(_ p: String) -> String? {
        if p.count < minPassphraseLength { return "Use at least \(minPassphraseLength) characters. Anyone who gets the file can try passphrases offline." }
        if Set(p).count < 5 { return "That passphrase has too few different characters." }
        let lower = p.lowercased()
        for weak in ["password", "passw0rd", "1234567890", "qwertyuiop", "mobiledba"] where lower.contains(weak) { return "That passphrase is too easy to guess." }
        return nil
    }

    // MARK: crypto

    struct Envelope: Codable, Equatable {
        var format = Transfer.format
        var version = Transfer.version
        var kdf = Transfer.kdfName
        var rounds = Transfer.defaultRounds
        var salt: String
        var nonce: String
        var data: String
        var tag: String

        var aad: Data { Data("\(format)|\(version)|\(kdf)|\(rounds)|\(salt)".utf8) }
    }

    static func deriveKey(passphrase: String, salt: Data, rounds: Int) -> SymmetricKey? {
        var out = [UInt8](repeating: 0, count: 32)
        let pass = Array(passphrase.precomposedStringWithCanonicalMapping.utf8)       // the same bytes for the same typed text on any phone
        let status = pass.withUnsafeBufferPointer { p in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: Int8.self), pass.count,
                                     s.bindMemory(to: UInt8.self).baseAddress!, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(rounds), &out, out.count)
            }
        }
        return status == kCCSuccess ? SymmetricKey(data: out) : nil
    }

    /// Exposed for the known-answer test of the key derivation.
    static func pbkdf2(_ passphrase: String, salt: Data, rounds: Int, length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        let pass = Array(passphrase.utf8)
        _ = pass.withUnsafeBufferPointer { p in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: Int8.self), pass.count,
                                     s.bindMemory(to: UInt8.self).baseAddress!, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(rounds), &out, out.count)
            }
        }
        return out
    }

    static func seal(_ payload: TransferPayload, passphrase: String, rounds: Int = defaultRounds) throws -> Data {
        if let problem = passphraseProblem(passphrase) { throw TransferError.weakPassphrase(problem) }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        let plain = try e.encode(payload)
        var saltBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else { throw TransferError.invalidContent("No randomness available.") }
        let salt = Data(saltBytes)
        guard let key = deriveKey(passphrase: passphrase, salt: salt, rounds: rounds) else { throw TransferError.unsafeKeyDerivation }
        var env = Envelope(rounds: rounds, salt: salt.base64EncodedString(), nonce: "", data: "", tag: "")
        let nonce = AES.GCM.Nonce()
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce, authenticating: env.aad)
        env.nonce = Data(nonce).base64EncodedString()
        env.data = box.ciphertext.base64EncodedString()
        env.tag = box.tag.base64EncodedString()
        let out = JSONEncoder()
        out.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try out.encode(env)
    }

    /// `minimumRounds` is a parameter only so tests can use cheap settings; the app always uses the default floor.
    static func open(_ file: Data, passphrase: String, minimumRounds: Int = minRounds) throws -> TransferPayload {
        guard file.count <= maxFileBytes else { throw TransferError.tooLarge }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: file), env.format == format else { throw TransferError.notAnExport }
        guard env.version == version else { throw TransferError.unsupportedVersion(env.version) }
        guard env.kdf == kdfName, (minimumRounds ... maxRounds).contains(env.rounds) else { throw TransferError.unsafeKeyDerivation }
        guard let salt = Data(base64Encoded: env.salt), salt.count >= 16, salt.count <= 64,
              let nonceData = Data(base64Encoded: env.nonce), let nonce = try? AES.GCM.Nonce(data: nonceData),
              let cipher = Data(base64Encoded: env.data), let tag = Data(base64Encoded: env.tag), tag.count == 16 else { throw TransferError.notAnExport }
        guard let key = deriveKey(passphrase: passphrase, salt: salt, rounds: env.rounds) else { throw TransferError.unsafeKeyDerivation }
        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: cipher, tag: tag),
              let plain = try? AES.GCM.open(box, using: key, authenticating: env.aad) else { throw TransferError.wrongPassphraseOrDamaged }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        do { return try d.decode(TransferPayload.self, from: plain) }
        catch { throw TransferError.invalidContent("it cannot be read.") }
    }

    // MARK: building and checking

    static func payload(databases: [DirectDatabase], groupOrder: [String], includeSecrets: Bool,
                        secrets: (DirectDatabase) -> (password: String, ssh: String, key: String)) -> TransferPayload {
        TransferPayload(createdAt: Date(), includesSecrets: includeSecrets, groupOrder: groupOrder, entries: databases.map { db in
            let s: (password: String, ssh: String, key: String) = includeSecrets ? secrets(db) : (password: "", ssh: "", key: "")
            return TransferPayload.Entry(database: db, password: includeSecrets ? s.password : nil,
                                         sshPassword: includeSecrets && db.ssh.enabled && !db.ssh.useKey ? s.ssh : nil,
                                         sshKey: includeSecrets && db.ssh.enabled && db.ssh.useKey ? s.key : nil)
        })
    }

    /// The name of the file: the date, never a database name.
    static func fileName(now: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "MobileDBA-%04d-%02d-%02d.%@", c.year ?? 0, c.month ?? 0, c.day ?? 0, fileExtension)
    }

    struct ImportPlan: Equatable {
        var toAdd: [TransferPayload.Entry] = []          // already with new ids and tidied fields
        var alreadyHere: [String] = []                   // names of databases that exist on this phone with the same address and user
        var problems: [String] = []                      // entries that were not valid, with the reason
        var groupOrder: [String] = []
        var includesSecrets = false
    }

    static func same(_ a: DirectDatabase, _ b: DirectDatabase) -> Bool {
        a.kind == b.kind && a.host.compare(b.host, options: .caseInsensitive) == .orderedSame && a.port == b.port
            && a.database == b.database && a.username == b.username
    }

    /// Decides what an import would do, without doing it. Every field of a file from outside is checked or tidied here.
    static func plan(_ payload: TransferPayload, existing: [DirectDatabase]) throws -> ImportPlan {
        guard payload.app == "MobileDBA" else { throw TransferError.notAnExport }
        guard payload.version == version else { throw TransferError.unsupportedVersion(payload.version) }
        guard payload.entries.count <= maxEntries else { throw TransferError.invalidContent("it holds more than \(maxEntries) databases.") }
        var plan = ImportPlan(includesSecrets: payload.includesSecrets)
        var taken = existing
        for (i, e) in payload.entries.enumerated() {
            var db = e.database
            let label = db.name.isEmpty ? "entry \(i + 1)" : "\"\(String(db.name.prefix(40)))\""
            db.name = String(db.name.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(80))
            db.host = db.host.trimmingCharacters(in: .whitespacesAndNewlines)
            db.username = db.username.trimmingCharacters(in: .whitespacesAndNewlines)
            db.group = DatabaseGrouping.normalize(db.group)
            db.allowMaintenance = false            // likewise: running maintenance is switched on by the owner of this phone, never by a file
            db.allowAdmin = false                  // changing users and permissions is switched on by the owner of this phone, never by a file
            if db.host.isEmpty || db.host.count > 255 { plan.problems.append("\(label): no valid host."); continue }
            if !(1 ... 65535).contains(db.port) { plan.problems.append("\(label): the port is not valid."); continue }
            if db.database.isEmpty || db.database.count > 128 { plan.problems.append("\(label): no valid database name."); continue }
            if db.username.isEmpty || db.username.count > 128 { plan.problems.append("\(label): no valid user name."); continue }
            if db.ssh.enabled, !(1 ... 65535).contains(db.ssh.port) { plan.problems.append("\(label): the SSH port is not valid."); continue }
            if db.ssh.host.count > 255 || db.ssh.username.count > 128 { plan.problems.append("\(label): the SSH settings are not valid."); continue }
            if db.name.isEmpty { db.name = db.host }
            if taken.contains(where: { same($0, db) }) { plan.alreadyHere.append(db.name); continue }
            db.id = UUID()                         // a new identity here: it can never overwrite something on this phone
            taken.append(db)
            plan.toAdd.append(TransferPayload.Entry(database: db, password: e.password.map { String($0.prefix(4096)) },
                                                    sshPassword: e.sshPassword.map { String($0.prefix(4096)) }, sshKey: e.sshKey.map { String($0.prefix(20_000)) }))
        }
        plan.groupOrder = payload.groupOrder.prefix(100).map { DatabaseGrouping.normalize($0) }.filter { !$0.isEmpty }
        return plan
    }
}

extension Settings {
    /// Saves what `Transfer.plan` decided. Returns how many were added.
    @discardableResult
    func apply(_ plan: Transfer.ImportPlan) -> Int {
        for e in plan.toAdd {
            save(e.database, password: e.password ?? "", sshPassword: e.sshPassword ?? "", sshKey: e.sshKey ?? "")
        }
        mergeGroupOrder(plan.groupOrder)
        return plan.toAdd.count
    }
}
