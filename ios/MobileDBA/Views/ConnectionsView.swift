import SwiftUI

/// F34: Tools > Connections. Who is using the connections, grouped by user, application, client address or database. Reloads every few seconds
/// while the screen is open (and only then).
struct ConnectionsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var sessions: [DBSession] = []
    @State private var limit: Int?
    @State private var seesAll = true
    @State private var grouping: ConnectionGrouping = .user
    @State private var error: String?
    @State private var loaded = false
    @State private var updated: Date?

    private var backend: Backend { settings.backend(for: target) }
    private var groups: [ConnectionGroup] { ConnectionGroups.group(sessions, by: grouping) }
    private var totals: ConnectionGroups.Totals { ConnectionGroups.totals(sessions) }

    var body: some View {
        List {
            Section {
                Picker("Group by", selection: $grouping) { ForEach(ConnectionGrouping.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("connGrouping")
            }
            if loaded {
                if !seesAll {
                    Section {
                        Label("This user sees only its own connections: PostgreSQL hides the other users' sessions from it. Give it the pg_monitor role (or pg_read_all_stats) to see them all.", systemImage: "eye.slash")
                            .font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("connHidden")
                    }
                }
                let notes = ConnectionGroups.findings(groups, totals: totals, limit: seesAll ? limit : nil)
                if !notes.isEmpty {
                    Section {
                        ForEach(notes, id: \.self) { Text($0).font(.footnote).accessibilityIdentifier("connFinding") }
                    }
                }
                Section {
                    ForEach(groups) { g in
                        NavigationLink { ConnectionGroupView(target: target, grouping: grouping, key: g.key) } label: { row(g) }
                            .accessibilityIdentifier("connGroup-\(g.key)")
                    }
                } header: {
                    HStack { Text("\(groups.count) \(grouping.rawValue.lowercased())s · \(totals.total) connections"); Spacer(); if let updated { Text(AutoRefresh.stamp(updated)).font(.caption2) } }
                } footer: {
                    Text("From the sessions the database reports, every 5 seconds while this screen is open. Idle in a transaction means the session started one and is doing nothing: it holds locks and stops vacuum.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the connections", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if loaded && sessions.isEmpty { ContentUnavailableView("No other connections", systemImage: "person.slash").accessibilityIdentifier("connEmpty") }
            else if !loaded { ProgressView() }
        }
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func row(_ g: ConnectionGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(g.key).font(.body).lineLimit(1)
                Spacer()
                Text("\(g.total)").font(.headline.monospacedDigit())
            }
            GeometryReader { geo in
                let all = max(1, totals.total)
                HStack(spacing: 1) {
                    segment(g.active, .green, geo.size.width, all)
                    segment(g.idle, .gray.opacity(0.5), geo.size.width, all)
                    segment(g.idleInTransaction, .orange, geo.size.width, all)
                    segment(g.other, .secondary.opacity(0.4), geo.size.width, all)
                    Spacer(minLength: 0)
                }
            }.frame(height: 6)
            Text(summary(g)).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func segment(_ n: Int, _ color: Color, _ width: CGFloat, _ all: Int) -> some View {
        Rectangle().fill(color).frame(width: n == 0 ? 0 : max(3, width * CGFloat(n) / CGFloat(all)))
    }

    private func summary(_ g: ConnectionGroup) -> String {
        var parts = ["\(g.active) active", "\(g.idle) idle"]
        if g.idleInTransaction > 0 { parts.append("\(g.idleInTransaction) idle in transaction" + (g.oldestIdleInTransaction.map { " (oldest \(formatDuration($0)))" } ?? "")) }
        if g.other > 0 { parts.append("\(g.other) other") }
        return parts.joined(separator: " · ")
    }

    @MainActor private func load() async {
        do {
            sessions = try await backend.sessions(minSeconds: 0)
            limit = (try? await backend.metricSample())?.maxConnections
            seesAll = await backend.seesAllSessions()
            error = nil
            updated = Date()
        } catch { if !(error is CancellationError) { sessions = []; self.error = error.localizedDescription } }
        loaded = true
    }
}

/// The sessions of one group, each leading to the session screen (where, if allowed, it can be cancelled or ended).
struct ConnectionGroupView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let grouping: ConnectionGrouping
    let key: String
    @State private var sessions: [DBSession] = []
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section("\(sessions.count) connections of \(key)") {
                ForEach(sessions) { s in
                    NavigationLink { SessionDetailView(target: target, session: s) { await load() } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(s.id) · \(s.state ?? "?") · \(s.durationText)").font(.callout.monospaced())
                            Text([s.user, s.database, s.application].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            if let q = s.query, !q.isEmpty, ConnectionGroups.state(s) != .idle { Text(q).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
                        }
                    }.accessibilityIdentifier("connSession-\(s.id)")
                }
            }
        }
        .overlay { if let error { ContentUnavailableView("Cannot read the connections", systemImage: "exclamationmark.triangle", description: Text(error)) } }
        .navigationTitle(key)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do {
            sessions = ConnectionGroups.group(try await backend.sessions(minSeconds: 0), by: grouping).first { $0.key == key }?.sessions
                .sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) } ?? []
            error = nil
        } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
