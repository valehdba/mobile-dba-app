import SwiftUI

/// Settings > Alerts (F18): a notification when a database turns critical, checked in the background. Off until the user turns it on.
struct AlertsSection: View {
    @EnvironmentObject var settings: Settings
    @State private var enabled = AlertPrefs.enabled()
    @State private var onUnreachable = AlertPrefs.onUnreachable()
    @State private var quiet = AlertPrefs.quietHours()
    @State private var snoozes = AlertPrefs.snoozes()
    @State private var choosingSnooze = false
    @State private var denied = false
    @State private var running = false
    @State private var result: String?
    @State private var lastRun: Date? = Self.storedLastRun()
    @State private var lastAlert: String? = UserDefaults.standard.string(forKey: AlertPrefs.lastAlertKey)

    private static func storedLastRun() -> Date? {
        let t = UserDefaults.standard.double(forKey: AlertPrefs.lastRunKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    var body: some View {
        Section {
            Toggle("Alert when a database turns critical", isOn: Binding(get: { enabled }, set: { on in Task { await set(on) } }))
                .accessibilityIdentifier("alertsToggle")
            if denied {
                Text("Notifications are switched off for this app. Turn them on in the iPhone Settings > Notifications > MobileDBA, then try again.")
                    .font(.footnote).foregroundStyle(.red).accessibilityIdentifier("alertsDenied")
            }
            if enabled {
                Toggle("Also when a database cannot be reached", isOn: Binding(get: { onUnreachable }, set: { on in
                    onUnreachable = on
                    UserDefaults.standard.set(on, forKey: AlertPrefs.unreachableKey)
                }))
                .accessibilityIdentifier("alertsUnreachableToggle")
                Toggle("Quiet hours", isOn: Binding(get: { quiet.enabled }, set: { quiet.enabled = $0; AlertPrefs.save(quiet) }))
                    .accessibilityIdentifier("quietToggle")
                if quiet.enabled {
                    DatePicker("From", selection: minuteBinding(\.startMinute), displayedComponents: .hourAndMinute).accessibilityIdentifier("quietFrom")
                    DatePicker("Until", selection: minuteBinding(\.endMinute), displayedComponents: .hourAndMinute).accessibilityIdentifier("quietUntil")
                    if quiet.startMinute == quiet.endMinute {
                        Text("From and Until are the same time, so there are no quiet hours.").font(.footnote).foregroundStyle(.orange)
                    } else {
                        Text("No alerts from \(QuietHours.label(quiet.startMinute)) to \(QuietHours.label(quiet.endMinute)). A database still critical afterwards is alerted at the first check after that.")
                            .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("quietSummary")
                    }
                }
                snoozeRows
                if !AlertScheduler.backgroundRefreshAvailable {
                    Text("Background App Refresh is off for this app, so nothing is checked while it is closed. Turn it on in the iPhone Settings > General > Background App Refresh.")
                        .font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("alertsNoBackground")
                }
                Button {
                    Task { await checkNow() }
                } label: {
                    HStack { Text("Check now"); if running { ProgressView() } }
                }
                .disabled(running || settings.databases.isEmpty)
                .accessibilityIdentifier("alertsCheckNow")
                if let result { Text(result).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("alertsResult") }
                if let lastRun {
                    Text("Last check: \(lastRun.formatted(date: .abbreviated, time: .shortened))").font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("alertsLastRun")
                }
                if let lastAlert {
                    Text("Last alert: \(lastAlert)").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("alertsLastAlert")
                }
            }
        } header: { Text("Alerts") } footer: {
            Text("Best effort, not a monitoring system: iOS decides when the app may check, about every 15 minutes at the soonest and often much less, and not at all if Background App Refresh or notifications are off or the phone is in Low Power Mode. A notification shows only the database name and the level. While alerts are on, the database passwords are stored so they can be read in the background after the first unlock since the phone started (a weaker Keychain setting than the default); turning alerts off puts it back.")
        }
    }

    /// F39: databases silenced for a while (from the Snooze button of an alert, or here), and a way to snooze one.
    @ViewBuilder private var snoozeRows: some View {
        let now = Date()
        ForEach(settings.databases) { db in
            if let end = snoozes.end(of: db.id, at: now) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(db.name.isEmpty ? db.host : db.name)
                        Text("Snoozed until \(end.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("End") { snoozes.end(db.id); AlertPrefs.save(snoozes) }.buttonStyle(.borderless).accessibilityIdentifier("snoozeEnd-\(db.name)")
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("snoozeRow-\(db.name)")
            }
        }
        if !settings.databases.isEmpty {
            Button("Snooze a database…") { choosingSnooze = true }
                .accessibilityIdentifier("snoozeMenu")
                .confirmationDialog("Snooze which database, and for how long?", isPresented: $choosingSnooze, titleVisibility: .visible) {
                    ForEach(settings.databases) { db in
                        ForEach(SnoozeChoice.allCases) { c in
                            Button((db.name.isEmpty ? db.host : db.name) + ": " + String(localized: String.LocalizationValue(c.label))) { snoozes.snooze(db.id, c, now: Date()); AlertPrefs.save(snoozes) }
                        }
                    }
                }
        }
    }

    /// A time of day (minutes after midnight) as a Date the picker can edit.
    private func minuteBinding(_ key: WritableKeyPath<QuietHours, Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: quiet[keyPath: key] / 60, minute: quiet[keyPath: key] % 60, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            quiet[keyPath: key] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            AlertPrefs.save(quiet)
        })
    }

    @MainActor private func set(_ on: Bool) async {
        denied = false
        result = nil
        if on {
            guard await SystemNotifier.shared.requestPermission() else { denied = true; return }
            enabled = true
            UserDefaults.standard.set(true, forKey: AlertPrefs.enabledKey)
            settings.applyAlertKeychainClass(enabled: true)
            AlertScheduler.schedule()
        } else {
            enabled = false
            UserDefaults.standard.set(false, forKey: AlertPrefs.enabledKey)
            settings.applyAlertKeychainClass(enabled: false)
            AlertScheduler.cancel()
        }
    }

    @MainActor private func checkNow() async {
        running = true
        result = nil
        defer { running = false }
        let r = await AlertRunner.run(settings: settings, notifier: SystemNotifier.shared, respectQuiet: false)
        let sent = r.alerts.count
        result = "Checked \(r.checked) database(s), \(sent) alert(s) sent." + (r.skipped > 0 ? " \(r.skipped) skipped: the password could not be read." : "")
        lastRun = Self.storedLastRun()
        lastAlert = UserDefaults.standard.string(forKey: AlertPrefs.lastAlertKey)
    }
}
