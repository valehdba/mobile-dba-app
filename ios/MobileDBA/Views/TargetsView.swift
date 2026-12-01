import SwiftUI

struct TargetsView: View {
    @EnvironmentObject var settings: Settings
    @State private var showSettings = false
    @StateObject private var statusStore = StatusStore()

    var body: some View {
        NavigationStack {
            List {
                ForEach(settings.databases) { db in
                    row(db.asTarget, subtitle: db.summary + (db.allowKill ? " · kill enabled" : " · read-only"), name: db.name.isEmpty ? db.host : db.name,
                        status: statusStore.status(for: db.id), refreshing: statusStore.refreshing.contains(db.id))
                }
            }
            .refreshable { await statusStore.refresh(settings, force: true) }
            .task {
                await statusStore.refresh(settings)
                while !Task.isCancelled {                      // while the list is on screen: look again every minute
                    try? await Task.sleep(nanoseconds: UInt64(StatusSchedule.autoInterval * 1_000_000_000))
                    await statusStore.refresh(settings)
                }
            }
            .onAppear { Task { await statusStore.refresh(settings) } }                      // back from a database: a quick look, if it has been a while
            .onChange(of: settings.databases) { Task { await statusStore.refresh(settings) } }   // one was added or edited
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

    private func row(_ t: Target, subtitle: String, name: String, status: DatabaseStatus, refreshing: Bool) -> some View {
        NavigationLink(value: t) {
            HStack(alignment: .top, spacing: 10) {
                StatusDot(level: status.level, refreshing: refreshing)
                    .accessibilityIdentifier("dbStatusDot-\(name)")
                    .accessibilityValue(status.level.accessibilityName)
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.name)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    Text(status.summary).font(.caption).foregroundStyle(status.level.textColor).lineLimit(3)
                        .accessibilityIdentifier("dbStatus-\(name)")
                }
            }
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

/// The coloured mark on a database row.
struct StatusDot: View {
    let level: DatabaseStatus.Level
    let refreshing: Bool

    var body: some View {
        ZStack {
            Image(systemName: level.symbol).foregroundStyle(level.color).font(.title3)
            if refreshing { ProgressView().controlSize(.small).offset(x: 12, y: -12) }
        }
        .frame(width: 28, height: 28)
    }
}

extension DatabaseStatus.Level {
    var symbol: String {
        switch self {
        case .checking: return "circle.dotted"
        case .healthy: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        case .unreachable: return "wifi.slash"
        case .limited: return "questionmark.circle"
        }
    }
    var color: Color {
        switch self {
        case .checking, .limited: return .secondary
        case .healthy: return .green
        case .warning: return .orange
        case .critical, .unreachable: return .red
        }
    }
    var textColor: Color { self == .healthy || self == .checking || self == .limited ? .secondary : color }
    var accessibilityName: String {
        switch self {
        case .checking: return "checking"
        case .healthy: return "healthy"
        case .warning: return "warning"
        case .critical: return "critical"
        case .unreachable: return "unreachable"
        case .limited: return "limited"
        }
    }
}
