import SwiftUI

/// F87: the statements that used the most CPU, and the sessions that are on CPU right now. Read-only.
struct TopCpuView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var result: TopCpu?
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
                                Text("CPU \(Int((p.share(ofType: "CPU") * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.green) }
                            if let q = p.sql, !q.isEmpty { Text(oneLine(q)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3) }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("cpuNow-\(p.id)")
                    }
                } header: { Text("On CPU right now") } footer: {
                    Text("Active sessions that were running, not waiting, in most of 5 snapshots taken over one second.")
                }
            }
            if let r = result, r.available {
                let issues = TopCpuRules.assess(r)
                Section("Needs attention") {
                    if issues.isEmpty { Label("No statement dominates the CPU", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("topCpuAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("topCpuIssue") }
                }
                Section {
                    ForEach(TopCpuRules.ranked(r.statements)) { row($0) }
                } header: { Text("Most CPU since the statistics started") } footer: {
                    Text(footer(r))
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read statements", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if let r = result, !r.available { ContentUnavailableView("Top SQL by CPU unavailable", systemImage: "puzzlepiece.extension", description: Text(r.reason ?? "")) }
            else if let r = result, r.statements.isEmpty, !loading { ContentUnavailableView("No statements recorded yet", systemImage: "tray") }
            else if loading && result == nil { ProgressView() }
        }
        .navigationTitle("Top SQL by CPU")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @ViewBuilder private func row(_ s: CpuStatement) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(s.user ?? "?").font(.headline)
                Spacer()
                Text(formatMs(s.cpuMs)).font(.title3.monospacedDigit().bold()).accessibilityIdentifier("cpuMs")
            }
            Text(oneLine(s.query)).font(.caption.monospaced()).lineLimit(3).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Badge(text: String(format: "%.0f%% of CPU", s.shareOfCpu), color: s.shareOfCpu >= 30 ? .red : .blue)
                Badge(text: s.calls == 1 ? "1 call" : "\(compactCount(s.calls)) calls", color: .teal)
                Badge(text: "\(formatMs(s.cpuPerCallMs)) / call", color: .gray)
                if s.cpuOfElapsed < 20, s.elapsedMs > 0 { Badge(text: "mostly waiting", color: .orange) }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine).accessibilityIdentifier("cpuStatement")
    }

    private func footer(_ r: TopCpu) -> String {
        var parts = [r.estimated ? "CPU is estimated: execution time minus time reading and writing data files (it still includes lock and other waits)"
                                 : "CPU time from v$sqlstats; statistics are kept while cursors stay in the shared pool"]
        parts.append("total \(formatMs(r.totalCpuMs))")
        if let s = r.statsSinceSeconds { parts.append("statistics since \(formatDuration(s)) ago") }
        return parts.joined(separator: " · ")
    }

    private func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private func load() async {
        loading = true
        defer { loading = false }
        async let sampled = try? backend.sessionWaits(samples: 5, intervalMs: 200)
        do { result = try await backend.topCpu(limit: 25); error = nil }
        catch { result = nil; self.error = DirectErrors.describe(error) }
        now = TopCpuRules.onCpuNow(await sampled ?? [])
    }
}
