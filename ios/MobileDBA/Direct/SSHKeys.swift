import CryptoKit
import Foundation
import NIOSSH

/// SSH login keys (F17): reading an OpenSSH private key, making a new Ed25519 one, and showing the public half.
/// The private key lives only in the Keychain of this iPhone (see `Settings.sshKey(for:)`); it is never logged or sent anywhere,
/// the server only sees a signature made with it.
enum SSHKeys {
    enum KeyError: LocalizedError, Equatable {
        case empty
        case notOpenSSH
        case passphraseProtected
        case unsupported(String)
        case damaged

        var errorDescription: String? {
            switch self {
            case .empty: return "Paste the private key first."
            case .notOpenSSH:
                return "This is not an OpenSSH private key. It must start with \"-----BEGIN OPENSSH PRIVATE KEY-----\". An old RSA or PEM key can be converted on a computer with: ssh-keygen -p -N \"\" -o -f keyfile (this removes the passphrase), but RSA keys are not supported here: use Ed25519 or ECDSA."
            case .passphraseProtected:
                return "This key is protected by a passphrase, which this version cannot unlock. Generate a new key here, or make an Ed25519 key without a passphrase for this phone: ssh-keygen -t ed25519 -f phone_key"
            case let .unsupported(type): return "The key type \"\(type)\" is not supported. Use Ed25519 or ECDSA (nistp256, nistp384, nistp521)."
            case .damaged: return "The key is damaged or incomplete. Paste the whole file, including the BEGIN and END lines."
            }
        }
    }

    private static let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let end = "-----END OPENSSH PRIVATE KEY-----"
    private static let magic = Array("openssh-key-v1".utf8) + [0]

    // MARK: reading

    /// Parses an unencrypted OpenSSH private key (Ed25519 or ECDSA).
    static func parse(_ text: String) throws -> NIOSSHPrivateKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw KeyError.empty }
        guard trimmed.hasPrefix(begin), trimmed.hasSuffix(end) else { throw KeyError.notOpenSSH }
        let body = trimmed.dropFirst(begin.count).dropLast(end.count).filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(body)) else { throw KeyError.damaged }

        var r = Reader(Array(data))
        guard r.take(magic.count) == magic else { throw KeyError.damaged }
        guard let cipher = r.string(), let kdf = r.string(), r.string() != nil, let count = r.uint32() else { throw KeyError.damaged }
        guard String(decoding: cipher, as: UTF8.self) == "none", String(decoding: kdf, as: UTF8.self) == "none" else {
            throw KeyError.passphraseProtected
        }
        guard count == 1, r.string() != nil, let blob = r.string() else { throw KeyError.damaged }

        var p = Reader(blob)
        guard let c1 = p.uint32(), let c2 = p.uint32(), c1 == c2 else { throw KeyError.damaged }   // equal check words: not garbled
        guard let typeBytes = p.string() else { throw KeyError.damaged }
        let type = String(decoding: typeBytes, as: UTF8.self)
        switch type {
        case "ssh-ed25519":
            guard let pub = p.string(), let priv = p.string(), pub.count == 32, priv.count == 64 else { throw KeyError.damaged }
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: priv.prefix(32)),
                  Array(key.publicKey.rawRepresentation) == pub else { throw KeyError.damaged }
            return NIOSSHPrivateKey(ed25519Key: key)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard p.string() != nil, p.string() != nil, let d = p.string() else { throw KeyError.damaged }
            let scalar = Array(d.drop { $0 == 0 })               // an mpint has a leading zero byte when its top bit is set
            do {
                switch type {
                case "ecdsa-sha2-nistp256": return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: pad(scalar, 32)))
                case "ecdsa-sha2-nistp384": return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: pad(scalar, 48)))
                default: return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: pad(scalar, 66)))
                }
            } catch { throw KeyError.damaged }
        default:
            throw KeyError.unsupported(type)
        }
    }

    private static func pad(_ bytes: [UInt8], _ length: Int) -> [UInt8] {
        bytes.count >= length ? bytes : [UInt8](repeating: 0, count: length - bytes.count) + bytes
    }

    /// Why a pasted text is not usable as a key, or nil if it is (an empty text has no problem to show yet).
    static func problem(_ text: String) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        do { _ = try parse(text); return nil } catch { return error.localizedDescription }
    }

    /// The one-line public key (for `authorized_keys`) and its SHA256 fingerprint, or nil if the key cannot be read.
    static func publicInfo(_ text: String) -> (line: String, fingerprint: String)? {
        guard let key = try? parse(text) else { return nil }
        let line = String(openSSHPublicKey: key.publicKey)
        guard let fp = SSHHostKeys.fingerprint(openSSHPublicKey: line) else { return nil }
        return (line, fp)
    }

    // MARK: making a key

    /// A new Ed25519 key as an unencrypted OpenSSH private key file. `comment` is only a label inside the file.
    static func generateEd25519(comment: String = "mobiledba") -> String {
        serialize(Curve25519.Signing.PrivateKey(), comment: comment)
    }

    static func serialize(_ key: Curve25519.Signing.PrivateKey, comment: String) -> String {
        let pub = Array(key.publicKey.rawRepresentation)
        let seed = Array(key.rawRepresentation)
        var pubBlob = Writer(); pubBlob.string(Array("ssh-ed25519".utf8)); pubBlob.string(pub)

        var priv = Writer()
        let check = UInt32.random(in: 0 ... UInt32.max)
        priv.uint32(check); priv.uint32(check)
        priv.string(Array("ssh-ed25519".utf8)); priv.string(pub); priv.string(seed + pub); priv.string(Array(comment.utf8))
        var pad: UInt8 = 1
        while priv.bytes.count % 8 != 0 { priv.bytes.append(pad); pad += 1 }

        var out = Writer()
        out.bytes = magic
        out.string(Array("none".utf8)); out.string(Array("none".utf8)); out.string([])
        out.uint32(1); out.string(pubBlob.bytes); out.string(priv.bytes)

        let b64 = Data(out.bytes).base64EncodedString()
        var lines: [String] = []
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: 70, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i ..< j])); i = j
        }
        return ([begin] + lines + [end]).joined(separator: "\n") + "\n"
    }

    // MARK: wire format

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0
        init(_ b: [UInt8]) { bytes = b }
        mutating func take(_ n: Int) -> [UInt8]? {
            guard n >= 0, pos + n <= bytes.count else { return nil }
            defer { pos += n }
            return Array(bytes[pos ..< pos + n])
        }
        mutating func uint32() -> UInt32? { take(4).map { $0.reduce(0) { ($0 << 8) | UInt32($1) } } }
        mutating func string() -> [UInt8]? { uint32().flatMap { take(Int($0)) } }
    }

    private struct Writer {
        var bytes: [UInt8] = []
        mutating func uint32(_ v: UInt32) { bytes += [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        mutating func string(_ b: [UInt8]) { uint32(UInt32(b.count)); bytes += b }
    }
}
