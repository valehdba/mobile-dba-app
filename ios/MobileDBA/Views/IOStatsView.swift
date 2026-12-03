import SwiftUI

/// F58: who does the server's I/O (pg_stat_io, PostgreSQL 16+). Read-only.
struct IOStatsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: IOReport?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let r = report {
                let found = IORules.findings(r)
                Section {
                    if found.filter({ $0.severity >= .warning }).isEmpty { Label("Backends are not doing the writing", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("ioOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : (i.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"))
                                .foregroundStyle(i.severity == .critical ? .red : (i.severity == .warning ? .orange : .blue))
                        }.accessibilityIdentifier("ioFinding")
                    }
                } header: { Text("Needs attention") }
                Section {
                    ForEach(r.rows) { b in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(b.backendType).font(.subheadline.weight(.semibold))
                            Text("reads \(compactCount(b.reads)) · writes \(compactCount(b.writes)) · cache hits \(compactCount(b.hits))").font(.caption).foregroundStyle(.secondary)
                            Text("evictions \(compactCount(b.evictions)) · extends \(compactCount(b.extends)) · fsyncs \(compactCount(b.fsyncs))" + (r.trackIOTiming ? " · read \(Int(b.readMs)) ms · write \(Int(b.writeMs)) ms" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine).accessibilityIdentifier("io-\(b.backendType)")
                    }
                } header: { Text("By kind of process") } footer: {
                    Text("Counts of block operations since " + (r.statsReset.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "the statistics were last reset") + ". Backends should read; the background writer and the checkpointer should write.")
                }
            }
        }
        .overlay {
            if let error, report == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("I/O")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { report = try await backend.ioReport(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
