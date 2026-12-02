import SwiftUI

/// F37: Tools > Autovacuum. What autovacuum is doing, which tables it is behind on, how old the transaction IDs are, and how fast they are being used.
/// Reloads every 10 seconds while the screen is open (and only then). Read-only.
struct AutovacuumView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject private var history = HistoryStore.shared
    let target: Target

    @State private var report: AutovacuumReport?
    @State private var progress: [JobProgress] = []
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }
    private var database: DirectDatabase? { settings.database(for: target) }

    var body: some View {
        List {
            if let r = report {
                let findings = Autovacuum.findings(r, limits: database?.limits ?? .standard)
                Section {
                    if findings.isEmpty {
                        Label("Autovacuum looks healthy", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("avHealthy")
                    }
                    ForEach(findings) { f in
                        Label {
                            Text(f.text).font(.footnote)
                        } icon: {
                            Image(systemName: f.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(f.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("avFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    Text("Autovacuum \(r.settings.enabled ? "is on" : "is OFF") · up to \(r.settings.maxWorkers) workers · looks every \(r.settings.naptimeSeconds) s · emergency freezing at \(XIDForecast.millions(Double(r.settings.freezeMaxAge))) million transaction IDs.")
                        .accessibilityIdentifier("avSettings")
                }
                Section {
                    if r.workers.isEmpty { Text("No autovacuum worker is running right now.").foregroundStyle(.secondary).accessibilityIdentifier("avNoWorkers") }
                    ForEach(r.workers) { w in worker(w) }
                } header: { Text("Running now") }

                Section {
                    if let f = database.map({ history.xidForecast($0) }) {
                        if let s = XIDForecast.sentence(f) { Text(s).font(.footnote).accessibilityIdentifier("avForecast") }
                        else if case let .notEnough(why) = f.state { Text(why.replacingOccurrences(of: "size readings", with: "readings")).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("avForecastWait") }
                    }
                    if let a = r.databaseXidAge { kv("Oldest database", "\(XIDForecast.age(a)) (\(String(format: "%.1f", Double(a) / Double(XIDForecast.wraparoundLimit) * 100)) % of the limit)") }
                    ForEach(r.oldest) { t in age(t, freeze: r.settings.freezeMaxAge) }
                } header: { Text("Oldest transaction IDs") } footer: {
                    Text("Age counts the transactions since a table was last frozen. Autovacuum freezes a table when it passes \(XIDForecast.millions(Double(r.settings.freezeMaxAge))) million; at about 2,100 million the database stops accepting writes.")
                }

                if !r.behind.isEmpty {
                    Section {
                        ForEach(r.behind) { b in behind(b, now: r.now) }
                    } header: { Text("Behind") } footer: {
                        Text("Tables with dead rows at least twice the point where autovacuum starts (its threshold plus its scale factor times the rows), or switched off, or never autovacuumed.")
                    }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read autovacuum", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("Autovacuum")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    private func kv(_ k: LocalizedStringKey, _ v: String) -> some View { HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }.font(.subheadline) }

    private func worker(_ w: AutovacuumWorker) -> some View {
        let job = progress.first { $0.session.hasSuffix("\(w.pid)") }
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(w.table ?? "(a table)").font(.callout.monospaced()).lineLimit(1)
                Spacer()
                if w.toPreventWraparound { Text("emergency").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2).background(.red.opacity(0.15), in: Capsule()).foregroundStyle(.red) }
            }
            Text("\(w.operation)" + (w.runningSeconds.map { " · running \(OracleHealth.duration($0))" } ?? "") + (w.database.map { " · \($0)" } ?? "")).font(.caption).foregroundStyle(.secondary)
            if let f = job?.fraction { ProgressView(value: f); Text((job?.phase ?? "") + ((job?.stepOnly ?? false) ? " · this step" : "")).font(.caption2).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("avWorker-\(w.pid)")
    }

    private func age(_ t: TableXID, freeze: Int64) -> some View {
        let frac = min(1, Double(t.xidAge) / Double(XIDForecast.wraparoundLimit))
        let mark = min(1, Double(freeze) / Double(XIDForecast.wraparoundLimit))
        return VStack(alignment: .leading, spacing: 3) {
            HStack { Text(t.display).font(.callout.monospaced()).lineLimit(1); Spacer(); Text(XIDForecast.ageShort(t.xidAge)).font(.callout.monospacedDigit()) }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(frac >= 0.7 ? Color.red : (frac >= 0.45 ? Color.orange : Color.green)).frame(width: max(3, geo.size.width * frac))
                    Rectangle().fill(.primary.opacity(0.5)).frame(width: 1.5).offset(x: geo.size.width * mark)
                }
            }.frame(height: 6)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("avAge-\(t.id)")
    }

    private func behind(_ b: AutovacuumBehind, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(b.id).font(.callout.monospaced()).lineLimit(1); Spacer(); Text(b.deadTuples.formatted()).font(.callout.monospacedDigit()) }
            Text(String(format: "%.1f× its start point", b.ratio) + " · " + (b.autovacuumDisabled ? "autovacuum off for this table" : (b.lastAutovacuum.map { "last autovacuum \(OracleHealth.duration(now.timeIntervalSince($0))) ago" } ?? "never autovacuumed")))
                .font(.caption).foregroundStyle(b.autovacuumDisabled ? .orange : .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("avBehind-\(b.id)")
    }

    @MainActor private func load() async {
        do {
            report = try await backend.autovacuum()
            progress = (try? await backend.jobProgress())?.filter { $0.kind.hasPrefix("Autovac") } ?? []
            error = nil
        } catch { if !(error is CancellationError) { report = nil; self.error = error.localizedDescription } }
    }
}
