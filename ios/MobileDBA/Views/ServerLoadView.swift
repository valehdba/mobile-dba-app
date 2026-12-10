import SwiftUI
import Charts

/// F85: CPU, I/O, sessions and work of the database server, live while the screen is open (every 5 seconds), with the last few minutes as small charts.
struct ServerLoadView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var snapshot: LoadSnapshot?
    @State private var previous: LoadReading?
    @State private var series: [String: [Double]] = [:]
    @State private var error: String?
    @State private var updated: Date?
    static let interval: UInt64 = 5_000_000_000
    static let keep = 60                                   // five minutes of readings

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let s = snapshot {
                let issues = ServerLoad.assess(s)
                Section {
                    if issues.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("loadAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("loadIssue") }
                } header: {
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        Text("Live").accessibilityIdentifier("loadLive")
                        Spacer()
                        if let updated { Text(AutoRefresh.stamp(updated)).font(.caption2) }
                    }
                }
                ForEach(LoadGroup.allCases, id: \.self) { g in
                    let rows = s.metrics.filter { $0.group == g }
                    if !rows.isEmpty {
                        Section(LocalizedStringKey(g.rawValue)) { ForEach(rows) { row($0) } }
                    }
                }
                Section {
                    if s.measuring { Text("Measuring: the rates appear after the second reading.").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("loadMeasuring") }
                    ForEach(s.notes, id: \.self) { Text(LocalizedStringKey($0)).font(.footnote).foregroundStyle(.orange) }
                    if let c = s.cores { LabeledContent("CPU cores", value: "\(c)").font(.footnote).accessibilityIdentifier("loadCores") }
                } footer: {
                    Text(target.kind == .oracle
                         ? "Rates are the change of the counters in v$sysstat, v$osstat and v$sys_time_model between two readings; sessions come from v$session. Needs SELECT_CATALOG_ROLE."
                         : "Rates are the change of the counters in pg_stat_database and pg_stat_wal between two readings, for all databases of the server. PostgreSQL cannot see the host's CPU: \"Sessions on CPU\" counts the active sessions that are not waiting. For the host's own load and memory use Tools > Server resources (over SSH).")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the load", systemImage: "exclamationmark.triangle", description: Text(error)).accessibilityIdentifier("loadError") }
            else if snapshot == nil { ProgressView() }
        }
        .navigationTitle("Server load")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {                       // ends with the screen
                await load()
                try? await Task.sleep(nanoseconds: Self.interval)
            }
        }
    }

    @ViewBuilder private func row(_ m: LoadMetric) -> some View {
        let points = series[m.id] ?? []
        HStack(spacing: 10) {
            Text(LocalizedStringKey(m.title)).font(.subheadline)
            Spacer(minLength: 4)
            if points.count >= 3 {
                Chart { ForEach(Array(points.enumerated()), id: \.offset) { i, v in LineMark(x: .value("t", i), y: .value("v", v)).foregroundStyle(.blue) } }
                    .chartXAxis(.hidden).chartYAxis(.hidden).chartYScale(domain: .automatic(includesZero: true))
                    .frame(width: 80, height: 26)
            }
            Text(m.text).font(.headline.monospacedDigit()).frame(minWidth: 84, alignment: .trailing)
        }
        .accessibilityElement(children: .combine).accessibilityIdentifier("load-\(m.id)")
    }

    private func load() async {
        do {
            let reading = try await backend.serverLoad()
            let snap = ServerLoad.snapshot(reading, previous: previous)
            for m in snap.metrics { series[m.id, default: []].append(m.value); if series[m.id]!.count > Self.keep { series[m.id]!.removeFirst() } }
            snapshot = snap; previous = reading; updated = Date(); error = nil
        } catch {
            if !(error is CancellationError) { snapshot = nil; self.error = DirectErrors.describe(error) }
        }
    }
}
