import SwiftUI

/// Standbys, replication slots and lag (PostgreSQL). Works whether the target is a primary or a standby.
struct ReplicationView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var status: ReplicationStatus?
    @State private var error: String?
    @State private var loading = false

    private var client: APIClient { APIClient(baseURL: settings.baseURL, token: settings.token) }

    var body: some View {
        List {
            if let st = status {
                Section {
                    HStack {
                        SeverityIcon(severity: st.severity)
                        Text(st.role == "primary" ? "Primary" : "Standby").font(.headline)
                        Spacer()
                        Text(st.severity.rawValue.capitalized).foregroundStyle(st.severity.color)
                    }
                }
                if !st.missing.isEmpty {
                    Section("Missing standbys") {
                        ForEach(st.missing, id: \.self) { name in
                            HStack {
                                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name).font(.headline)
                                    Text("Expected by the gateway configuration, but not connected").font(.footnote).foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
                if let sb = st.standby {
                    Section("This server is a standby") {
                        LabeledContent("WAL receiver", value: sb.receiverStatus ?? "not running")
                        if let host = sb.senderHost { LabeledContent("Streaming from", value: host) }
                        if let s = sb.replayLagSeconds { LabeledContent("Replay lag", value: formatDuration(s)) }
                        if let b = sb.replayBacklogBytes { LabeledContent("Received, not replayed", value: formatBytes(b)) }
                        if sb.replayPaused { Label("Replay is paused", systemImage: "pause.circle").foregroundStyle(.orange) }
                        IssueList(issues: sb.issues, severity: sb.severity)
                    }
                }
                if st.standby == nil || !st.replicas.isEmpty {
                    Section("Standbys") {
                        if st.replicas.isEmpty { Text("No standbys connected").foregroundStyle(.secondary) }
                        ForEach(st.replicas) { ReplicaRow(replica: $0) }
                    }
                }
                if !st.slots.isEmpty {
                    Section("Replication slots") { ForEach(st.slots) { SlotRow(slot: $0) } }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if loading && status == nil { ProgressView() }
        }
        .navigationTitle("Replication")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            status = try await client.replication(target: target.id)
            error = nil
        } catch {
            status = nil
            self.error = error.localizedDescription
        }
    }
}

extension Severity {
    var color: Color { self == .ok ? .green : (self == .warning ? .orange : .red) }
    var symbol: String { self == .ok ? "checkmark.circle.fill" : (self == .warning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill") }
}

struct SeverityIcon: View {
    let severity: Severity
    var body: some View { Image(systemName: severity.symbol).foregroundStyle(severity.color) }
}

struct IssueList: View {
    let issues: [String]
    let severity: Severity
    var body: some View {
        ForEach(issues, id: \.self) { Text($0).font(.footnote).foregroundStyle(severity.color) }
    }
}

struct ReplicaRow: View {
    let replica: ReplicaInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SeverityIcon(severity: replica.severity)
                Text(replica.name.isEmpty ? (replica.client ?? "unnamed") : replica.name).font(.headline)
                Spacer()
                if let st = replica.state { Badge(text: st, color: st == "streaming" ? .green : .orange) }
                if let sync = replica.syncState { Badge(text: sync, color: .blue) }
            }
            HStack(spacing: 12) {
                if let b = replica.replayLagBytes { Text("replay \(formatBytes(b)) behind") }
                if let s = replica.replayLagSeconds ?? replica.flushLagSeconds ?? replica.writeLagSeconds {
                    Text(String(format: "%.1f s", s))
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if let c = replica.client { Text(c).font(.caption2).foregroundStyle(.secondary) }
            IssueList(issues: replica.issues, severity: replica.severity)
        }
    }
}

struct SlotRow: View {
    let slot: SlotInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SeverityIcon(severity: slot.severity)
                Text(slot.slotName).font(.headline)
                Spacer()
                Badge(text: slot.active ? "active" : "inactive", color: slot.active ? .green : .orange)
                Badge(text: slot.slotType, color: .blue)
            }
            HStack(spacing: 12) {
                if let b = slot.retainedBytes { Text("retains \(formatBytes(b)) WAL") }
                if let w = slot.walStatus { Text("wal: \(w)") }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            IssueList(issues: slot.issues, severity: slot.severity)
        }
    }
}
