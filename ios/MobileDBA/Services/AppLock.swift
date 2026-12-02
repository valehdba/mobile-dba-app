import Foundation
import SwiftUI

/// F11: an optional lock on the whole app. When switched on, opening the app, or coming back to it from the background, asks for Face ID
/// (or the device passcode); until then a cover hides everything. Off by default.
@MainActor
final class AppLock: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var isLocked: Bool
    @Published private(set) var message: String?

    private let defaults: UserDefaults
    private let authenticate: (String) async throws -> Void
    private static let key = "appLockEnabled"
    /// For code that runs outside the app's screens (F24: Shortcuts): is the app lock on?
    nonisolated static func isOn(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: key) }

    init(defaults: UserDefaults = .standard, authenticate: @escaping (String) async throws -> Void = { try await BiometricGate.authenticate(reason: $0) }) {
        self.defaults = defaults
        self.authenticate = authenticate
        #if DEBUG
        if defaults.bool(forKey: "resetDirectDatabases") { defaults.removeObject(forKey: Self.key) }   // UI tests start unlocked and off
        #endif
        let on = defaults.bool(forKey: Self.key)
        enabled = on
        isLocked = on            // a cold start with the lock on begins locked
    }

    /// The app went to the background: lock it (when the lock is on).
    func lockForBackground() { if enabled { isLocked = true } }

    /// Ask the owner to prove it. Nothing is unlocked unless the device says yes.
    func unlock() async {
        guard isLocked else { return }
        do {
            try await authenticate("Unlock MobileDBA")
            isLocked = false
            message = nil
        } catch {
            message = Self.plain(error)
        }
    }

    /// The gate's messages end with "Nothing was changed.", which is about killing sessions.
    private static func plain(_ error: Error) -> String {
        error.localizedDescription.replacingOccurrences(of: " Nothing was changed.", with: "")
    }

    /// Switching the lock on or off asks for Face ID first: on, so that a device that cannot authenticate never locks you out of your own app;
    /// off, so that someone holding an unlocked phone cannot just remove it. Returns whether the setting now matches `on`.
    @discardableResult
    func setEnabled(_ on: Bool) async -> Bool {
        guard on != enabled else { return true }
        do {
            try await authenticate(on ? "Turn on the app lock" : "Turn off the app lock")
        } catch {
            message = Self.plain(error)
            return false
        }
        enabled = on
        isLocked = false
        message = nil
        defaults.set(on, forKey: Self.key)
        return true
    }
}

/// What covers the app while it is locked, and in the app switcher.
struct LockCoverView: View {
    @ObservedObject var lock: AppLock
    let showUnlock: Bool

    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
                Text("MobileDBA is locked").font(.headline).accessibilityIdentifier("lockCover")
                if showUnlock {
                    if let m = lock.message { Text(m).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal) }
                    Button { Task { await lock.unlock() } } label: { Label("Unlock", systemImage: "faceid") }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("unlockButton")
                }
            }
        }
    }
}
