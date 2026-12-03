import SwiftUI

/// F60: the database report. Runs every read-only check, shows each as it finishes, and shares the result as Markdown.
struct HealthReportView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var sections: [ReportSection] = []
    @State private var running = false
    @State private var done = false
    @State private var version: String?
    @State private var finishedAt = Date()

    private var backend: Backend { settings.backend(for: target) }
    private var database: DirectDatabase? { settings.database(for: target) }
    private var markdown: String { HealthReport.markdown(name: target.name, version: version, date: finishedAt, sections: sections) }

    var body: some View {
        List {
            Section {
                Button { Task { await run() } } label: { Label(done ? "Run the report again" : "Run the report", systemImage: "play.circle") }.disabled(running).accessibilityIdentifier("reportRun")
            } footer: { Text("Runs the read-only checks of the other screens, a few at a time, and lists what needs attention. Nothing is changed. Share it as Markdown for a handover or a ticket.") }
            if running { Section { HStack { ProgressView(); Text("\(sections.count) of \(HealthReport.checks(backend: backend, limits: database?.limits ?? .standard).count) checks done").font(.footnote).foregroundStyle(.secondary) } } }
            ForEach(sections) { s in
                Section {
                    switch s.status {
                    case let .notChecked(why): Label("Not checked: \(why)", systemImage: "questionmark.circle").font(.footnote).foregroundStyle(.secondary)
                    case .ok where s.lines.isEmpty: Label("Nothing needs attention", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
                    default:
                        ForEach(Array(s.lines.sorted { $0.severity > $1.severity }.enumerated()), id: \.offset) { _, l in
                            Label { Text(l.text).font(.footnote) } icon: {
                                Image(systemName: l.severity == .critical ? "xmark.octagon.fill" : (l.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"))
                                    .foregroundStyle(l.severity == .critical ? .red : (l.severity == .warning ? .orange : .blue))
                            }
                        }
                    }
                } header: { Text(LocalizedStringKey(s.title)) }.accessibilityIdentifier("reportSection-\(s.title)")
            }
        }
        .navigationTitle("Database report")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if done { ToolbarItem(placement: .topBarTrailing) { ShareLink(item: markdown) { Image(systemName: "square.and.arrow.up") }.accessibilityIdentifier("reportShare") } } }
    }

    @MainActor private func run() async {
        running = true; done = false; sections = []
        defer { running = false }
        let all = try? await backend.settings()
        version = all?.first { $0.name == "server_version" }?.value
        if let all, let id = database?.id { ConfigHistoryStore.shared.record(all, for: id) }          // F63
        let checks = HealthReport.checks(backend: backend, limits: database?.limits ?? .standard)
        let order = checks.map(\.title)
        let result = await HealthReport.run(checks) { s in await MainActor.run { sections.append(s) } }
        sections = result.sorted { (order.firstIndex(of: $0.title) ?? 0) < (order.firstIndex(of: $1.title) ?? 0) }
        finishedAt = Date(); done = true
    }
}
