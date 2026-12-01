import SwiftUI

@main
struct MobileDBAApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = Settings()

    var body: some Scene {
        WindowGroup {
            TargetsView()
                .environmentObject(settings)
        }
    }
}
