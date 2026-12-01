import SwiftUI

struct TargetsView: View {
    @EnvironmentObject var settings: Settings
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(settings.databases) { db in
                    row(db.asTarget, subtitle: db.summary + (db.allowKill ? " · kill enabled" : " · read-only"))
                }
            }
            .overlay {
                if settings.databases.isEmpty {
                    ContentUnavailableView {
                        Label("No databases yet", systemImage: "externaldrive.badge.plus")
                    } description: {
                        Text("Add a database in Settings: its address, port, name, user and password. This phone connects to it directly.")
                    } actions: {
                        Button("Add a database") { showSettings = true }.buttonStyle(.borderedProminent).accessibilityIdentifier("emptyAddButton")
                    }
                }
            }
            .navigationTitle("Databases")
            .navigationDestination(for: Target.self) { TargetDetailView(target: $0) }
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityIdentifier("settingsButton") }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func row(_ t: Target, subtitle: String) -> some View {
        NavigationLink(value: t) {
            Label {
                VStack(alignment: .leading) {
                    Text(t.name)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: t.kind.icon) }
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { DatabasesSection() }
                .navigationTitle("Settings")
                .toolbar { Button("Done") { dismiss() }.accessibilityIdentifier("settingsDoneButton") }
        }
    }
}
