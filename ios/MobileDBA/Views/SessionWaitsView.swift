import SwiftUI

/// F86: wait events by session: for every active session, what it waited on during a short sampling window. Read-only.
struct SessionWaitsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    enum Window: Int, CaseIterable, Identifiable {
        case short = 5, medium = 15, long = 25
        var id: Int { rawValue }
        var label: String { "\(rawValue * 200 / 1000) s" }
    }

    @State private var window: Window = .short
    @State private var profiles: [SessionWaitProfile] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                Picker("Sampling window", selection: $window) { ForEach(Window.allCases) { Text($0.label).tag($0) } }.pickerStyle(.segmented)
            } footer: {
                Text("The active sessions are looked at every 200 ms. For each session this counts what it waited on; a session that is running and not waiting counts as CPU.")
            }
            if !profiles.isEmpty {
                let issues = SessionWaits.assess(profiles)
                Section("Needs attention") {
                    if issues.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("sessionWaitsAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("sessionWaitsIssue") }
                }
                Section {
                    ForEach(profiles) { row($0) }
                } header: { Text("Sessions, busiest first") } footer: {
                    Text("\(profiles.count) active session\(profiles.count == 1 ? "" : "s"). The id is the PostgreSQL pid or the Oracle sid,serial#, the same as on the session screens.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read waits", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if profiles.isEmpty && loaded && !loading {
                ContentUnavailableView("No active sessions", systemImage: "moon.zzz", description: Text("Nothing was running during the sample.")).accessibilityIdentifier("sessionWaitsEmpty")
            } else if loading && !loaded { ProgressView("Sampling…") }
        }
        .navigationTitle("Waits by session")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: window) { await load() }
    }

    @ViewBuilder private func row(_ p: SessionWaitProfile) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(p.id).font(.headline.monospacedDigit())
                Text(p.user ?? "").font(.subheadline)
                Spacer()
                Text("active \(Int((p.activeShare * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            ForEach(p.events.prefix(4)) { e in
                HStack(spacing: 6) {
                    Circle().fill(WaitColor.color(for: e.waitType)).frame(width: 8, height: 8)
                    Text(e.waitEvent).font(.caption.monospaced()).lineLimit(1)
                    Spacer()
                    Text("\(Int((Double(e.samples) / Double(max(p.activeSamples, 1)) * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if !p.blockedBy.isEmpty { Text("blocked by \(p.blockedBy.joined(separator: ", "))").font(.caption).foregroundStyle(.red) }
            if let d = p.database { Text([d, p.program].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            else if let a = p.program { Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let q = p.sql, !q.isEmpty { Text(q).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
        }
        .accessibilityElement(children: .combine).accessibilityIdentifier("sessionWait-\(p.id)")
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do { profiles = try await backend.sessionWaits(samples: window.rawValue, intervalMs: 200); error = nil }
        catch { profiles = []; self.error = DirectErrors.describe(error) }
        loaded = true
    }
}
