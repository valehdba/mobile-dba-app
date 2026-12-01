import SwiftUI

enum Mode: String, CaseIterable, Identifiable {
    case all = "All", longRunning = "Long", blocking = "Blocking", lockTree = "Tree"
    var id: String { rawValue }
}

struct TargetDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var mode: Mode = .longRunning
    @State private var rows: [DBSession] = []
    @State private var tree: [LockNode] = []
    @State private var thresholdSeconds = 60
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if mode == .longRunning {
                    Stepper("Older than \(thresholdSeconds)s", value: $thresholdSeconds, in: 5 ... 3600, step: 15)
                }
            }
            if mode == .lockTree {
                LockTreeSection(roots: tree, target: target) { await load() }
            } else {
                ForEach(rows) { s in
                    NavigationLink { SessionDetailView(target: target, session: s) { await load() } } label: { SessionRow(session: s) }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if (mode == .lockTree ? tree.isEmpty : rows.isEmpty) && !loading { ContentUnavailableView(mode == .lockTree ? "No blocking right now" : "Nothing to show", systemImage: "checkmark.circle") }
        }
        .navigationTitle(target.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if target.kind == .postgres {  // replication and wait events are PostgreSQL-only for now
                    NavigationLink { ReplicationView(target: target) } label: { Image(systemName: "arrow.left.arrow.right") }
                        .accessibilityLabel("Replication").accessibilityIdentifier("replicationButton")
                    NavigationLink { WaitEventsView(target: target) } label: { Image(systemName: "chart.bar.xaxis") }
                        .accessibilityLabel("Wait events").accessibilityIdentifier("waitEventsButton")
                }
                if target.kind == .oracle {
                    NavigationLink { TablespacesView(target: target) } label: { Image(systemName: "chart.pie") }
                        .accessibilityLabel("Tablespaces").accessibilityIdentifier("tablespacesButton")
                }
                NavigationLink { TopSqlView(target: target) } label: { Image(systemName: "list.number") }  // PostgreSQL and Oracle
                    .accessibilityLabel("Top SQL").accessibilityIdentifier("topSqlButton")
            }
        }
        .refreshable { await load() }
        .task(id: "\(mode.rawValue)-\(thresholdSeconds)") { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            switch mode {
            case .all: rows = try await backend.sessions(minSeconds: 0)
            case .longRunning: rows = try await backend.longRunning(minSeconds: thresholdSeconds)
            case .blocking: rows = try await backend.blocking()
            case .lockTree: tree = try await backend.lockTree()
            }
            error = nil
        } catch {
            rows = []
            tree = []
            self.error = error.localizedDescription
        }
    }
}

struct SessionRow: View {
    let session: DBSession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(session.user ?? "?").font(.headline)
                Text("#\(session.id)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(session.durationText).font(.subheadline.monospacedDigit())
            }
            HStack(spacing: 6) {
                if let st = session.state { Badge(text: st, color: .blue) }
                if !session.blocking.isEmpty { Badge(text: "blocking \(session.blocking.count)", color: .red) }
                if !session.blockedBy.isEmpty { Badge(text: "blocked", color: .orange) }
            }
            if let q = session.query, !q.isEmpty {
                Text(q).font(.caption.monospaced()).lineLimit(2).foregroundStyle(.secondary)
            }
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule()).foregroundStyle(color)
    }
}
