import Foundation
import Security

/// Key handling for kill approvals. Only Foundation + Security, so the very same file is compiled by the macOS cross-check
/// (scripts/proof_crosscheck.sh) to prove that what this code signs verifies on the gateway.
///
/// On a device the key lives in the Secure Enclave: it cannot be exported, and it can only be used after a Face ID match
/// (`.biometryCurrentSet`: adding a new face invalidates it, and the phone must be re-enrolled). The Simulator has no
/// Secure Enclave, so it gets an ordinary Keychain key: the same signatures, but nothing is hardware-bound there.
enum KeyCrypto {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func failure(_ what: String, _ error: Unmanaged<CFError>?) -> Error {
        if let error { return error.takeRetainedValue() as Error }  // keep the original (LAError cancellation, etc.)
        return Failure(message: what)
    }

    static func createKey(tag: String, secureEnclave: Bool, permanent: Bool = true) throws -> SecKey {
        var privateAttrs: [String: Any] = [
            kSecAttrIsPermanent as String: permanent,
            kSecAttrApplicationTag as String: Data(tag.utf8),
        ]
        var attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        if secureEnclave {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,  // needs a passcode; gone if the passcode is removed
                [.privateKeyUsage, .biometryCurrentSet],         // every use needs a Face ID match
                &error
            ) else { throw failure("Cannot create the access control (is a passcode and Face ID set up?)", error) }
            attrs[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
            privateAttrs[kSecAttrAccessControl as String] = access
        }
        attrs[kSecPrivateKeyAttrs as String] = privateAttrs
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw failure("Cannot create the approval key", error)
        }
        return key
    }

    /// The key reference. For a Secure Enclave key this does not prompt; the prompt comes when it is used to sign.
    static func loadKey(tag: String, context: AnyObject? = nil) -> SecKey? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item else { return nil }
        return unsafeBitCast(item, to: SecKey.self)
    }

    static func deleteKey(tag: String) {
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
        ] as CFDictionary)
    }

    /// The public key the way the gateway expects it: the uncompressed X9.63 point (0x04 || X || Y, 65 bytes).
    static func publicKeyX963(of privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw Failure(message: "Cannot read the public key") }
        var error: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw failure("Cannot export the public key", error)
        }
        return data
    }

    /// ECDSA P-256 over SHA-256, DER-encoded. On a Secure Enclave key this is where Face ID is asked for.
    static func sign(_ message: Data, with privateKey: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, &error) as Data? else {
            throw failure("Signing failed", error)
        }
        return signature
    }
}
