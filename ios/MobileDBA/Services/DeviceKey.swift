import Foundation
import LocalAuthentication

/// This iPhone's kill-approval key: enrolled once with an admin-issued code, then used to sign every real kill on databases
/// that require it. The gateway verifies the signature, so a stolen bearer token alone cannot terminate anything.
enum DeviceKey {
    static let tag = "az.postgresql.mobiledba.killkey.v1"
    private static let idDefaultsKey = "killKeyId"

    #if targetEnvironment(simulator)
    static let hardwareBacked = false  // no Secure Enclave in the Simulator: an ordinary Keychain key
    #else
    static let hardwareBacked = true
    #endif

    static var enrolledKeyId: String? { UserDefaults.standard.string(forKey: idDefaultsKey) }
    static var isEnrolled: Bool { enrolledKeyId != nil && KeyCrypto.loadKey(tag: tag) != nil }

    /// Creates a fresh key and registers its public half with the gateway (which needs the admin's one-time code).
    static func enroll(code: String, label: String, client: APIClient) async throws {
        remove()
        let key = try KeyCrypto.createKey(tag: tag, secureEnclave: hardwareBacked)
        do {
            let publicKey = try KeyCrypto.publicKeyX963(of: key)
            let id = try await client.enrollKey(code: code, publicKey: publicKey.base64EncodedString(), label: label)
            UserDefaults.standard.set(id, forKey: idDefaultsKey)
        } catch {
            KeyCrypto.deleteKey(tag: tag)  // never keep a key the gateway does not know
            throw error
        }
    }

    /// Signs on the phone. On a device iOS shows the Face ID prompt here: the Secure Enclave refuses to sign without a match.
    static func sign(_ message: String, reason: String) throws -> Data {
        let context = LAContext()
        context.localizedReason = reason
        guard let key = KeyCrypto.loadKey(tag: tag, context: context) else {
            throw KeyCrypto.Failure(message: "This iPhone has no approval key. Enroll it in Settings > Kill approval.")
        }
        do {
            return try KeyCrypto.sign(Data(message.utf8), with: key)
        } catch let error as NSError where error.domain == LAError.errorDomain
            && [LAError.userCancel.rawValue, LAError.systemCancel.rawValue, LAError.appCancel.rawValue].contains(error.code) {
            throw GateError.cancelled
        }
    }

    /// Forgets the key on this phone. The gateway keeps the public key until an admin revokes it.
    static func remove() {
        KeyCrypto.deleteKey(tag: tag)
        UserDefaults.standard.removeObject(forKey: idDefaultsKey)
    }
}
