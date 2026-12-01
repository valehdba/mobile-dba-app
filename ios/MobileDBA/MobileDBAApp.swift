import SwiftUI

@main
struct MobileDBAApp: App {
    @StateObject private var settings = Settings()

    var body: some Scene {
        WindowGroup {
            TargetsView()
                .environmentObject(settings)
        }
    }
}
