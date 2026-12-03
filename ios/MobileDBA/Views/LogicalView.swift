import SwiftUI

/// F51: logical replication (publications, subscriptions, logical slots). Read-only.
struct LogicalView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: LogicalReport?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }
    private var database: DirectDatabase? { settings.database(for: target) }

    var body: some View {
        List {
            if let r = report {
                let found = LogicalRules.findings(r, limits: database?.limits ?? .standard)
                let nothing = r.publications.isEmpty && r.subscriptions.isEmpty && r.slots.isEmpty
                Section {
                    if nothing { Label("No logical replication in this database", systemImage: "info.circle").foregroundStyle(.secondary).accessibilityIdentifier("logicalNothing") }
                    else if found.isEmpty { Label("Logical replication looks healthy", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("logicalOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("logicalFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    if r.isStandby { Text("This is a standby: slot positions are not measured here.") }
                }
                if !r.subscriptions.isEmpty {
                    Section("Subscriptions (this database follows)") {
                        ForEach(r.subscriptions) { s in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(s.name).font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(!s.enabled ? "disabled" : (s.workerRunning ? "running" : "no worker")).font(.caption)
                                        .foregroundStyle(!s.enabled ? Color.secondary : (s.workerRunning ? .green : .red))
                                }
                                Text("publications: " + s.publications.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                                Text("tables ready: \(s.tablesReady) of \(s.tablesTotal)" + (s.receiptAgeSeconds.map { " · last message \(OracleHealth.duration($0)) ago" } ?? "")).font(.caption).foregroundStyle(.secondary)
                                if let c = s.connection { Text(c).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3) }
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("logicalSub-\(s.name)")
                        }
                    }
                }
                if !r.publications.isEmpty {
                    Section("Publications (this database offers)") {
                        ForEach(r.publications) { p in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.subheadline.weight(.semibold))
                                Text((p.allTables ? "all tables" : "\(p.tables) table\(p.tables == 1 ? "" : "s")") + " · " + p.events).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("logicalPub-\(p.name)")
                        }
                    }
                }
                if !r.slots.isEmpty {
                    Section("Logical slots") {
                        ForEach(r.slots) { s in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(s.name).font(.subheadline.weight(.semibold)); Spacer(); Text(s.active ? "connected" : "not connected").font(.caption).foregroundStyle(s.active ? Color.green : .orange) }
                                Text((s.plugin ?? "?") + (s.retainedBytes.map { " · keeps \(formatBytes($0)) of WAL" } ?? "") + (s.flushLagBytes.map { " · \(formatBytes($0)) not yet confirmed" } ?? "")).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("logicalSlot-\(s.name)")
                        }
                    }
                }
            }
        }
        .overlay {
            if let error, report == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("Logical replication")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { report = try await backend.logicalReport(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
