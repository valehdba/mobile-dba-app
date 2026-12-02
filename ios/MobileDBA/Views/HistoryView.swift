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
            spaceCard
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
                let walPts = History.walRate(shown)
                if !conns.isEmpty { connectionsCard(conns) }
                if !cache.isEmpty { cacheCard(cache) }
                if !waits.isEmpty { waitingCard(waits) }
                if !walPts.isEmpty { walCard(walPts) }
                if conns.isEmpty && cache.isEmpty && waits.isEmpty && walPts.isEmpty {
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
        guard let id else { return }
        #if DEBUG
        let seed = UserDefaults.standard.double(forKey: "seedGrowthPerDay")             // UI tests: five days of growth that never happened, so the forecast has something to say
        if seed > 0, (1 ..< 6).contains(store.sizePoints(id).count) { store.seedSizesForTesting(id, perDayBytes: seed) }
        #endif
        guard store.isDue(id) else { return }
        do {
            store.record(try await settings.backend(for: target).metricSample(), for: id)
            note = nil
        } catch {
            if !(error is CancellationError) { note = error.localizedDescription }
        }
    }

    // MARK: cards

    /// F31: the size of the databases over the last days, how fast it grows, and when the space the user set aside runs out.
    @ViewBuilder private var spaceCard: some View {
        if target.kind == .postgres, HistoryStore.enabled(), let db = settings.database(for: target) {
            let all = store.sizePoints(db.id)
            let f = store.forecast(db, now: now)
            let pts = all.count > 400 ? stride(from: 0, to: all.count, by: all.count / 400 + 1).map { all[$0] } : all
            let capacity = db.limits.clamped.spaceGiB
            Section {
                if pts.count >= 2 {
                    Chart {
                        ForEach(Array(pts.enumerated()), id: \.offset) { _, p in
                            LineMark(x: .value("Time", p.time), y: .value("GiB", Double(p.bytes) / 1_073_741_824)).foregroundStyle(.purple)
                        }
                        if capacity > 0 { RuleMark(y: .value("Space set aside", capacity)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3])).foregroundStyle(.red.opacity(0.6)) }
                    }
                    .frame(height: 140)
                    .accessibilityIdentifier("chartSpace")
                    .accessibilityLabel("Size of the databases, \(pts.count) points")
                }
                if let cur = f.currentBytes {
                    Text("Databases now: \(formatBytes(cur))\(all.last?.wholeServer == false ? " (only this database could be measured)" : "")")
                        .font(.subheadline).accessibilityIdentifier("spaceNow")
                }
                if case let .notEnough(why) = f.state {
                    Text(why).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("spaceNotEnough")
                } else {
                    if let g = f.growthSentence { Text(g).font(.footnote).accessibilityIdentifier("spaceGrowth") }
                    if let r = f.runOutSentence {
                        Text(r).font(.footnote).foregroundStyle(f.state == .overCapacity ? .red : .orange).accessibilityIdentifier("spaceRunOut")
                    } else if capacity == 0 {
                        Text("Set how much space the databases may use (edit the database, Alert limits) to see when it runs out.")
                            .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("spaceNoCapacity")
                    }
                }
            } header: { Text("Space") } footer: {
                Text("The total size of the databases, about every half hour, kept 60 days on this phone. Growth is the median pace of the last two weeks, so a one-off load or purge does not distort it; the forecast is a range, not a date. It counts the databases, not the disk.")
            }
        }
    }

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

    @ViewBuilder private func walCard(_ points: [History.Point]) -> some View {
        Section {
            Chart(points) { p in
                BarMark(x: .value("Time", p.time), y: .value("MiB per minute", p.value)).foregroundStyle(.teal)
            }
            .frame(height: 110)
            .accessibilityIdentifier("chartWal")
            .accessibilityLabel("WAL written, \(points.count) points")
            Text(describe(History.trend(points, minChange: 5), unit: " MiB/min", digits: 1)).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("trendWal")
        } header: { Text("WAL written") } footer: {
            Text("How much write-ahead log the server produced per minute between two samples. A burst is a bulk load, a big update or a vacuum.")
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
