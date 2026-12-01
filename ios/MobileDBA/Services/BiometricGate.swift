import LocalAuthentication

enum GateError: LocalizedError {
    case cancelled
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Authentication cancelled. Nothing was changed."
        case let .unavailable(why):
            return "Cannot verify it's you (\(why)). Set a device passcode or Face ID to use kill. Nothing was changed."
        }
    }
}

/// Face ID / Touch ID with device-passcode fallback. Fails closed: if the device cannot
/// authenticate the owner at all, the destructive action is refused.
enum BiometricGate {
    static func authenticate(reason: String) async throws {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "failBiometric") { throw GateError.cancelled }   // UI tests: the owner never gets through
        if UserDefaults.standard.bool(forKey: "skipBiometric") { return }  // UI tests on the Simulator (no Face ID there)
        #endif
        let context = LAContext()  // fresh context each time: no reuse of an earlier approval
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw GateError.unavailable(policyError?.localizedDescription ?? "authentication unavailable")
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if !ok { throw GateError.cancelled }
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            throw GateError.cancelled
        }
    }
}
