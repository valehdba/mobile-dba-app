import SwiftUI
import UserNotifications

@main
struct MobileDBAApp: App {
    @StateObject private var settings = Settings()
    @StateObject private var lock = AppLock()
    @StateObject private var themes = ThemeStore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var openedFile: OpenedFile?      // F23: an export file opened from Files or AirDrop

    init() {
        AlertScheduler.register()      // F18: must happen before the app finishes launching
        UNUserNotificationCenter.current().delegate = SystemNotifier.shared
        SystemNotifier.registerCategories()        // F39: Snooze buttons under an alert
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if !lock.isLocked {      // while locked nothing of the app is even in the view tree (screen readers included); open terminals end with it
                    TargetsView()
                        .environmentObject(settings)
                        .environmentObject(lock)
                        .environmentObject(themes)
                        .accessibilityHidden(lock.enabled && scenePhase != .active)
                }
                if lock.isLocked || (lock.enabled && scenePhase != .active) {
                    LockCoverView(lock: lock, showUnlock: scenePhase == .active)     // also hides the app in the app switcher
                }
            }
            .onOpenURL { url in if url.isFileURL { openedFile = OpenedFile(url: url) } }
            .sheet(item: Binding(get: { lock.isLocked ? nil : openedFile }, set: { openedFile = $0 })) { file in
                NavigationStack {
                    ImportView(preloaded: file.url).environmentObject(settings)
                        .toolbar { Button("Close") { openedFile = nil }.accessibilityIdentifier("importClose") }
                }
            }
            .preferredColorScheme(themes.palette.scheme)
            .tint(themes.theme == .classic ? nil : themes.palette.accent)
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { lock.lockForBackground(); AlertScheduler.schedule() }
                if phase == .active, lock.isLocked { Task { await lock.unlock() } }
            }
            .task {
                if lock.isLocked { await lock.unlock() }
                #if DEBUG
                if let path = UserDefaults.standard.string(forKey: "importFile") { openedFile = OpenedFile(url: URL(fileURLWithPath: path)) }     // UI tests: as if the file was opened
                #endif
            }
        }
    }
}
