import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushManager.shared.token = hex }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.status = "Push registration failed: \(error.localizedDescription)" }
    }

    // Show alerts as banners even while the app is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

@MainActor
final class PushManager: ObservableObject {
    static let shared = PushManager()

    @Published var token: String?
    @Published var status = ""

    #if DEBUG
    private let sandbox = true   // debug builds get sandbox APNs tokens
    #else
    private let sandbox = false
    #endif

    func requestAuthorization() async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "skipPush") { return }  // demo / UI tests: no permission prompt
        #endif
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted {
            UIApplication.shared.registerForRemoteNotifications()
            status = ""
        } else {
            status = "Notifications are off. Enable them in iOS Settings to get blocking alerts."
        }
    }

    /// Tell the gateway about this device. Safe to call repeatedly.
    func syncRegistration(client: APIClient) async {
        guard let token else { return }
        do {
            try await client.registerDevice(token: token, sandbox: sandbox)
        } catch {
            status = "Could not register for alerts: \(error.localizedDescription)"
        }
    }
}
