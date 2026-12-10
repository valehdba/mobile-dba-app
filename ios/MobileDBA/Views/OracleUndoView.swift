import SwiftUI

/// F84: undo (rollback segment) held by each session with an open transaction, biggest first. Read-only.
struct OracleUndoView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var sessions: [UndoSession] = []
    @State private var error: String?
    @State private var loaded = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if !sessions.isEmpty {
                let issues = UndoRules.assess(sessions)
                Section("Needs attention") {
                    if issues.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("undoAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("undoIssue") }
                }
                Section("Rollback segments") {
                    ForEach(UndoRules.bySegment(sessions), id: \.segment) { s in
                        HStack { Text(s.segment).font(.caption.monospaced()).lineLimit(1); Spacer()
                            Text("\(formatBytes(s.bytes)) · \(s.sessions)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("undoSegment-\(s.segment)")
                    }
                }
                Section {
                    ForEach(UndoRules.ranked(sessions)) { row($0) }
                } header: { Text("Sessions, most undo first") } footer: {
                    Text("From v$transaction joined to v$session. Total \(formatBytes(UndoRules.totalBytes(sessions))) held by \(sessions.count) open transaction\(sessions.count == 1 ? "" : "s"). The session id is sid,serial#, the same as on the session screens. Undo is released when the transaction commits or rolls back; a big rollback takes about as long as the work did.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read undo usage", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if sessions.isEmpty && loaded {
                ContentUnavailableView("No open transactions", systemImage: "checkmark.circle", description: Text("A session shows up here while it holds undo."))
                    .accessibilityIdentifier("undoEmpty")
            }
        }
        .navigationTitle("Undo usage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @ViewBuilder private func row(_ s: UndoSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("SID \(s.sid)").font(.headline.monospacedDigit())
                Text(s.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Text(formatBytes(s.bytes)).font(.headline.monospacedDigit()).accessibilityIdentifier("undoBytes")
            }
            HStack(spacing: 6) {
                Text(s.username ?? "background").font(.subheadline)
                Badge(text: s.sessionStatus.lowercased(), color: s.isIdle ? .orange : .green)
                Spacer()
                Text("open \(OracleHealth.duration(s.ageSeconds))").font(.caption).foregroundStyle(.secondary)
            }
            Text("\(s.rollbackSegment) · \(s.usedBlocks) blocks · \(s.usedRecords) records").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            if let p = s.program { Text([p, s.machine].compactMap { $0 }.joined(separator: " @ ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let q = s.sqlID { Text("SQL_ID \(q)").font(.caption.monospaced()).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine).accessibilityIdentifier("undo-\(s.sid)")
    }

    private func load() async {
        do { sessions = try await backend.undoUsage(); error = nil }
        catch { sessions = []; self.error = DirectErrors.describe(error) }
        loaded = true
    }
}
