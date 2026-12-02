import Charts
import SwiftUI

/// F21: the last day of connections, cache hit ratio and waiting sessions, kept on this phone. It fills while the app is open (the home list,
/// this screen) and when iOS lets the alert check run, so there are gaps while the app was closed, and they are shown as gaps.
struct HistoryView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject private var store = HistoryStore.shared
    let target: Target
    @State private var range: History.Range = .hour
    @State private var now = Date()
    @State private var note: String?
    @State private var confirmClear = false

    private var id: UUID? { UUID(uuidString: target.id.replacingOccurrences(of: DirectDatabase.targetPrefix, with: "")) }
    private var shown: [MetricSample] { id.map { History.within(store.samples($0), range: range, now: now) } ?? [] }

    var body: some View {
        List {
            Section {
                Picker("Range", selection: $range) { ForEach(History.Range.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("historyRange")
            }
            if !HistoryStore.enabled() {
                Section { Text("History is switched off in Settings > History. Nothing is being collected.").foregroundStyle(.secondary).accessibilityIdentifier("historyOff") }
            } else if shown.count < 2 {
                Section {
                    Text("Not enough history yet. It fills while the app is open: come back in a few minutes, or leave this screen open.")
                        .foregroundStyle(.secondary).accessibilityIdentifier("historyEmpty")
                }
            }
            if let note { Section { Text(note).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("historyNote") } }
            if shown.count >= 2 {
                let conns = History.connections(shown)
                let cache = History.cacheHit(shown)
                let waits = History.waiting(shown)
                if !conns.isEmpty { connectionsCard(conns) }
                if !cache.isEmpty { cacheCard(cache) }
                if !waits.isEmpty { waitingCard(waits) }
                if conns.isEmpty && cache.isEmpty && waits.isEmpty {
                    Section { Text("The database did not give any of these numbers to this user.").foregroundStyle(.secondary) }
                }
                Section {} footer: {
                    Text("\(shown.count) samples in this range, \(AutoRefresh.stamp(shown.last?.time)). Gaps are times the app was closed. Stored only on this iPhone, at most 24 hours, and never sent anywhere. Settings > History clears it.")
                        .accessibilityIdentifier("historyFooter")
                }
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clear", role: .destructive) { confirmClear = true }.disabled(shown.isEmpty).accessibilityIdentifier("historyClear")
            }
        }
        .confirmationDialog("Clear the history of this database?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { if let id { store.remove(id) } }
        }
        .task {
            // while the screen is open it keeps the history filling and the charts current
            while !Task.isCancelled {
                await sampleNow()
                now = Date()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func sampleNow() async {
        guard let id, store.isDue(id) else { return }
        do {
            store.record(try await settings.backend(for: target).metricSample(), for: id)
            note = nil
        } catch {
            if !(error is CancellationError) { note = error.localizedDescription }
        }
    }

    // MARK: cards

    private func describe(_ t: (trend: History.Trend, from: Double?, to: Double?), unit: String, digits: Int = 0) -> String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.\(digits)f", $0) + unit } ?? "?" }
        switch t.trend {
        case .notEnough: return "Not enough points to say how it is moving."
        case .steady: return "Steady, around \(f(t.to))."
        case .rising: return "Rising: \(f(t.from)) earlier, \(f(t.to)) now."
        case .falling: return "Falling: \(f(t.from)) earlier, \(f(t.to)) now."
        }
    }

    @ViewBuilder private func connectionsCard(_ points: [History.Point]) -> some View {
        let limit = History.maxConnections(shown)
        Section {
            Chart {
                ForEach(points) { p in
                    LineMark(x: .value("Time", p.time), y: .value("Connections", p.value), series: .value("Part", p.segment)).foregroundStyle(.blue)
                    PointMark(x: .value("Time", p.time), y: .value("Connections", p.value)).foregroundStyle(.blue).symbolSize(points.count < 40 ? 18 : 0)
                }
                if let limit { RuleMark(y: .value("Limit", limit)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3])).foregroundStyle(.red.opacity(0.6)) }
            }
            .chartYScale(domain: 0 ... Double(max(limit ?? 0, Int(points.map(\.value).max() ?? 1)) + 1))
            .frame(height: 140)
            .accessibilityIdentifier("chartConnections")
            .accessibilityLabel("Connections, \(points.count) points")
            Text(describe(History.trend(points, minChange: 3), unit: "") + (limit.map { " Limit \($0)." } ?? ""))
                .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("trendConnections")
        } header: { Text("Connections") }
    }

    @ViewBuilder private func cacheCard(_ points: [History.Point]) -> some View {
        let low = max(0, (points.map(\.value).min() ?? 90).rounded(.down) - 2)
        Section {
            Chart(points) { p in
                LineMark(x: .value("Time", p.time), y: .value("Cache hit %", p.value), series: .value("Part", p.segment)).foregroundStyle(.green)
                PointMark(x: .value("Time", p.time), y: .value("Cache hit %", p.value)).foregroundStyle(.green).symbolSize(points.count < 40 ? 18 : 0)
            }
            .chartYScale(domain: low ... 100)
            .frame(height: 140)
            .accessibilityIdentifier("chartCache")
            .accessibilityLabel("Cache hit ratio, \(points.count) points")
            Text(describe(History.trend(points, minChange: 2), unit: " %", digits: 1))
                .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("trendCache")
        } header: { Text("Cache hit ratio") } footer: {
            Text("Share of block reads served from memory between two samples. A point is only drawn when there was enough traffic to mean something.")
        }
    }

    @ViewBuilder private func waitingCard(_ points: [History.Point]) -> some View {
        Section {
            Chart(points) { p in
                BarMark(x: .value("Time", p.time), y: .value("Sessions waiting", p.value)).foregroundStyle(.orange)
            }
            .frame(height: 110)
            .accessibilityIdentifier("chartWaiting")
            .accessibilityLabel("Sessions waiting, \(points.count) points")
            Text(describe(History.trend(points, minChange: 2), unit: ""))
                .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("trendWaiting")
        } header: { Text("Sessions waiting") } footer: {
            Text("Active sessions that were waiting on a lock, I/O or another resource at the moment of the sample.")
        }
    }
}
