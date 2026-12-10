import SwiftUI

/// F88: the statements that did the most I/O, and the sessions that are waiting on I/O right now. Read-only.
struct TopIoView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var result: TopIo?
    @State private var now: [SessionWaitProfile] = []
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if !now.isEmpty {
                Section {
                    ForEach(now) { p in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(p.id).font(.headline.monospacedDigit()); Text(p.user ?? "").font(.subheadline); Spacer()
                                Text("I/O \(Int(((p.share(ofType: "IO") + p.share(ofType: "User I/O")) * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.blue) }
                            if let d = p.dominant { Text(d.waitEvent).font(.caption.monospaced()).foregroundStyle(.secondary) }
                            if let q = p.sql, !q.isEmpty { Text(oneLine(q)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3) }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("ioNow-\(p.id)")
                    }
                } header: { Text("Waiting on I/O right now") } footer: {
                    Text("Active sessions that waited for the disk in most of 5 snapshots taken over one second.")
                }
            }
            if let r = result, r.available {
                let issues = TopIoRules.assess(r)
                Section("Needs attention") {
                    if issues.isEmpty { Label("No statement dominates the I/O", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("topIoAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("topIoIssue") }
                }
                Section {
                    ForEach(TopIoRules.ranked(r.statements)) { row($0) }
                } header: { Text("Most I/O since the statistics started") } footer: {
                    Text(footer(r))
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read statements", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if let r = result, !r.available { ContentUnavailableView("Top SQL by I/O unavailable", systemImage: "puzzlepiece.extension", description: Text(r.reason ?? "")) }
            else if let r = result, r.statements.isEmpty, !loading { ContentUnavailableView("No statements with I/O yet", systemImage: "tray") }
            else if loading && result == nil { ProgressView() }
        }
        .navigationTitle("Top SQL by I/O")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @ViewBuilder private func row(_ s: IoStatement) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(s.user ?? "?").font(.headline)
                Spacer()
                Text(formatBytes(s.totalBytes)).font(.title3.monospacedDigit().bold()).accessibilityIdentifier("ioBytes")
            }
            Text(oneLine(s.query)).font(.caption.monospaced()).lineLimit(3).foregroundStyle(.secondary)
            Text(parts(s)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Badge(text: String(format: "%.0f%% of I/O", s.shareOfIo), color: s.shareOfIo >= 30 ? .red : .blue)
                Badge(text: s.calls == 1 ? "1 call" : "\(compactCount(s.calls)) calls", color: .teal)
                Badge(text: "\(formatBytes(s.bytesPerCall)) / call", color: .gray)
                if let t = s.ioTimeMs, t > 0 { Badge(text: "\(formatMs(t)) waiting", color: .orange) }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine).accessibilityIdentifier("ioStatement")
    }

    private func parts(_ s: IoStatement) -> String {
        var p = ["read \(formatBytes(s.readBytes))", "write \(formatBytes(s.writeBytes))"]
        if s.tempBytes > 0 { p.append("temp \(formatBytes(s.tempBytes))") }
        if let h = s.cacheHitPct { p.append(String(format: "cache hit %.0f%%", h)) }
        return p.joined(separator: " · ")
    }

    private func footer(_ r: TopIo) -> String {
        var parts = [r.source == "v$sqlstats" ? "Physical reads and writes from v$sqlstats; statistics are kept while cursors stay in the shared pool"
                                              : "Blocks read from outside shared_buffers (the operating system cache may have served them), blocks written and temporary file blocks, times the block size"]
        parts.append("total \(formatBytes(r.totalBytes))")
        if let s = r.statsSinceSeconds { parts.append("statistics since \(formatDuration(s)) ago") }
        return parts.joined(separator: " · ")
    }

    private func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private func load() async {
        loading = true
        defer { loading = false }
        async let sampled = try? backend.sessionWaits(samples: 5, intervalMs: 200)
        do { result = try await backend.topIo(limit: 25); error = nil }
        catch { result = nil; self.error = DirectErrors.describe(error) }
        now = TopIoRules.onIoNow(await sampled ?? [])
    }
}
