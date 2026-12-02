import SwiftUI

struct TargetsView: View {
    @EnvironmentObject var settings: Settings
    @State private var showSettings = false
    @State private var showFleet = false
    @StateObject private var statusStore = StatusStore()
    @EnvironmentObject var themes: ThemeStore

    var body: some View {
        NavigationStack {
            List {
                let groups = settings.groups
                if themes.theme != .classic, !settings.databases.isEmpty {
                    ThemedHomeSummary(levels: settings.databases.map { statusStore.status(for: $0.id).level })
                }
                let showHeaders = groups.contains { !$0.isUngrouped }          // no groups at all: the list looks as it always did
                ForEach(groups) { group in
                    Section {
                        if !showHeaders || !settings.isCollapsed(group.name) {
                            ForEach(themes.theme == .signal ? HomeOrder.worstFirst(group.databases, level: { statusStore.status(for: $0.id).level }) : group.databases) { db in
                                row(db.asTarget, subtitle: db.summary + (db.allowKill ? " · kill enabled" : " · read-only"), name: db.name.isEmpty ? db.host : db.name,
                                    status: statusStore.status(for: db.id), refreshing: statusStore.refreshing.contains(db.id))
                            }
                        }
                    } header: {
                        if showHeaders { groupHeader(group) }
                    }
                }
            }
            .themedList(themes)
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
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !settings.databases.isEmpty { Button { showFleet = true } label: { Image(systemName: "rectangle.grid.1x2") }.accessibilityIdentifier("fleetButton") }
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityIdentifier("settingsButton")
                }
            }
            .sheet(isPresented: $showFleet) { NavigationStack { FleetView().toolbar { ToolbarItem(placement: .topBarLeading) { Button("Close") { showFleet = false }.accessibilityIdentifier("fleetClose") } } } }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func groupHeader(_ group: DatabaseGroup) -> some View {
        let summary = GroupStatus.summarize(group.databases.map { statusStore.status(for: $0.id).level })
        let collapsed = settings.isCollapsed(group.name)
        return Button { withAnimation { settings.toggleCollapsed(group.name) } } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").rotationEffect(.degrees(collapsed ? 0 : 90)).font(.caption.bold()).frame(width: 14)
                Text(group.title).font(.headline).foregroundStyle(.primary)
                Text("\(group.databases.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: summary.level.symbol).foregroundStyle(summary.level.color).font(.caption)
                Text(summary.text).font(.caption).foregroundStyle(summary.level.textColor)
                    .accessibilityIdentifier("groupStatus-\(group.title)")
            }
            .textCase(nil)
            .contentShape(Rectangle())           // the whole row folds the group, not just the text (a plain button ignores empty space)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("groupHeader-\(group.title)")
        .accessibilityValue(collapsed ? "collapsed" : "expanded")
    }

    @ViewBuilder private func row(_ t: Target, subtitle: String, name: String, status: DatabaseStatus, refreshing: Bool) -> some View {
        if themes.theme != .classic {
            ThemedDatabaseRow(target: t, name: name, subtitle: subtitle, status: status, refreshing: refreshing).cardRow()
        } else { classicRow(t, subtitle: subtitle, name: name, status: status, refreshing: refreshing) }
    }

    private func classicRow(_ t: Target, subtitle: String, name: String, status: DatabaseStatus, refreshing: Bool) -> some View {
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
    @EnvironmentObject var lock: AppLock

    var body: some View {
        NavigationStack {
            Form {
                DatabasesSection()
                AppearanceSection()
                AlertsSection()
                WidgetSection()
                HistorySection()
                QuerySnapshotsSection()
                TransferSection()
                ChangeLogSection()
                Section {
                    Toggle("Lock the app with Face ID", isOn: Binding(get: { lock.enabled }, set: { on in Task { await lock.setEnabled(on) } }))
                        .accessibilityIdentifier("appLockToggle")
                    if let m = lock.message { Text(m).font(.footnote).foregroundStyle(.red) }
                } header: { Text("App lock") } footer: {
                    Text("Asks for Face ID (or the passcode) when the app opens and when you come back to it, and hides it in the app switcher. Turning it on or off asks first.")
                }
            }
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
