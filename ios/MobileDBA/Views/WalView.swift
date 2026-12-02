import SwiftUI

/// F41: Tools > WAL & checkpoints. Reloads every 5 seconds while the screen is open (and only then); the WAL rate is measured between two readings.
struct WalView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: WalReport?
    @State private var error: String?
    @State private var previous: (Date, Int64)?
    @State private var rate: Double?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let r = report {
                let findings = WalHealth.findings(r)
                Section {
                    if findings.isEmpty { Label("Checkpoints and WAL look fine", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("walHealthy") }
                    ForEach(findings) { f in
                        Label {
                            Text(f.text).font(.footnote)
                        } icon: {
                            Image(systemName: f.severity == .critical ? "xmark.octagon.fill" : (f.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"))
                                .foregroundStyle(f.severity == .critical ? .red : (f.severity == .warning ? .orange : .blue))
                        }.accessibilityIdentifier("walFinding")
                    }
                } header: { Text("Needs attention") }

                if let c = r.checkpoints {
                    Section {
                        GeometryReader { geo in
                            HStack(spacing: 1) {
                                Rectangle().fill(.green).frame(width: geo.size.width * (1 - c.requestedFraction))
                                Rectangle().fill(.orange).frame(width: geo.size.width * c.requestedFraction)
                            }
                        }.frame(height: 8)
                        kv("On schedule (timed)", c.timed.formatted(), id: "walTimed")
                        kv("Forced by WAL volume", "\(c.requested.formatted()) (\(Int((c.requestedFraction * 100).rounded())) %)", id: "walRequested")
                        if let w = c.writeMs, c.total > 0 { kv("Average write time", OracleHealth.duration(w / 1000 / Double(c.total)), id: "walWriteTime") }
                        if let b = c.buffersWritten { kv("Buffers written", b.formatted(), id: "walBuffers") }
                    } header: { Text("Checkpoints") } footer: {
                        Text("A forced checkpoint starts because WAL reached max_wal_size before the timer. Counters since " + (c.statsReset.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "the server started") + ".")
                    }
                }
                Section {
                    if let rate { kv("Writing now", "\(formatBytes(Int64(rate))) / s · about \(formatBytes(Int64(rate * 3600))) an hour", id: "walRate") }
                    else { Text("Measuring the WAL rate…").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("walRateWait") }
                    if let w = r.wal {
                        kv("Written since the counters started", formatBytes(w.bytes), id: "walBytes")
                        kv("Records", w.records.formatted(), id: "walRecords")
                        kv("Full-page images", "\(w.fullPageImages.formatted()) (\(Int((w.fpiFraction * 100).rounded())) %)", id: "walFpi")
                        kv("Buffers full", w.buffersFull.formatted(), id: "walBuffersFull")
                    }
                } header: { Text(r.inRecovery ? "WAL (this standby)" : "WAL") }
                Section {
                    kv("max_wal_size", WalHealth.sizeText(r.settings.maxWalSizeMB * (1 << 20)), id: "walSetMax")
                    kv("min_wal_size", WalHealth.sizeText(r.settings.minWalSizeMB * (1 << 20)), id: "walSetMin")
                    kv("checkpoint_timeout", OracleHealth.duration(Double(r.settings.checkpointTimeoutSeconds)), id: "walSetTimeout")
                    kv("checkpoint_completion_target", String(format: "%.2f", r.settings.completionTarget), id: "walSetTarget")
                    kv("wal_compression", r.settings.walCompression, id: "walSetCompression")
                    kv("wal_level", r.settings.walLevel, id: "walSetLevel")
                    kv("wal_buffers", WalHealth.sizeText(r.settings.walBuffersBytes), id: "walSetBuffers")
                    kv("archive_mode", r.settings.archiveMode, id: "walSetArchive")
                } header: { Text("Settings") } footer: {
                    Text("Read-only. PostgreSQL \(r.version / 10_000)\(r.version >= 170_000 ? " (checkpoint counters from pg_stat_checkpointer)" : " (checkpoint counters from pg_stat_bgwriter)").")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read WAL and checkpoints", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("WAL & checkpoints")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func kv(_ k: String, _ v: String, id: String) -> some View {
        HStack { Text(k).font(.subheadline); Spacer(); Text(v).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
            .accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }

    @MainActor private func load() async {
        do {
            let r = try await backend.walReport()
            if let pos = r.lsnBytes {
                if let p = previous, let rt = WalHealth.rate(from: p, to: (r.now, pos)) { rate = rt }
                previous = (r.now, pos)
            }
            report = r; error = nil
        } catch { if !(error is CancellationError) { report = nil; self.error = error.localizedDescription } }
    }
}
