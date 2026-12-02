import Foundation

// F21: a day of history on the phone, so "is it getting worse?" has an answer. Pure logic and the store; the queries are in
// MetricSampling.swift and the screen is Views/HistoryView.swift. Samples are numbers only (no names, SQL or data), kept in one file
// in the app's own folder, never sent anywhere, not included in backups, and capped by age and by count.

struct MetricSample: Codable, Equatable, Sendable {
    var time: Date
    var connections: Int?
    var maxConnections: Int?
    var waiting: Int?            // active sessions that are waiting on something other than being idle
    var cacheHits: Int64?        // cumulative counters since the server started: only the CHANGE between two samples means anything
    var cacheReads: Int64?

    private enum CodingKeys: String, CodingKey { case time = "t", connections = "c", maxConnections = "m", waiting = "w", cacheHits = "h", cacheReads = "r" }
}

enum History {
    static let window: TimeInterval = 24 * 3600          // how long samples are kept
    static let maxSamples = 1_500                        // per database: a day at one a minute, with room
    static let minSpacing: TimeInterval = 50             // a sample closer than this to the last one is not kept
    static let gap: TimeInterval = 10 * 60               // a longer silence breaks the line (the app was closed)
    static let minCacheTraffic: Int64 = 200              // fewer block reads than this between two samples say nothing about the hit ratio

    enum Range: String, CaseIterable, Identifiable {
        case hour = "1 h", sixHours = "6 h", day = "24 h"
        var id: String { rawValue }
        var seconds: TimeInterval { self == .hour ? 3600 : (self == .sixHours ? 6 * 3600 : window) }
    }

    /// Adds a sample: dropped when too close to the previous one; anything older than the window or beyond the cap is forgotten.
    static func appending(_ s: MetricSample, to list: [MetricSample], minSpacing: TimeInterval = History.minSpacing) -> [MetricSample] {
        var out = list
        if let last = out.last, s.time.timeIntervalSince(last.time) < minSpacing, s.time >= last.time { return list }
        out.append(s)
        out.sort { $0.time < $1.time }
        let cutoff = s.time.addingTimeInterval(-window)
        out.removeAll { $0.time < cutoff }
        if out.count > maxSamples { out.removeFirst(out.count - maxSamples) }
        return out
    }

    static func isDue(last: Date?, now: Date, minSpacing: TimeInterval = History.minSpacing) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= minSpacing || now < last
    }

    // MARK: chart data

    struct Point: Equatable, Identifiable {
        let time: Date
        let value: Double
        let segment: Int            // a new segment after a gap, so the line is not drawn across hours nobody looked
        var id: Date { time }
    }

    static func within(_ samples: [MetricSample], range: Range, now: Date) -> [MetricSample] {
        let from = now.addingTimeInterval(-range.seconds)
        return samples.filter { $0.time >= from && $0.time <= now.addingTimeInterval(60) }
    }

    private static func segmented(_ items: [(Date, Double)]) -> [Point] {
        var seg = 0
        var out: [Point] = []
        for (i, item) in items.enumerated() {
            if i > 0, item.0.timeIntervalSince(items[i - 1].0) > gap { seg += 1 }
            out.append(Point(time: item.0, value: item.1, segment: seg))
        }
        return out
    }

    static func connections(_ s: [MetricSample]) -> [Point] { segmented(s.compactMap { x in x.connections.map { (x.time, Double($0)) } }) }
    static func waiting(_ s: [MetricSample]) -> [Point] { segmented(s.compactMap { x in x.waiting.map { (x.time, Double($0)) } }) }

    /// The newest known connection limit (it rarely changes).
    static func maxConnections(_ s: [MetricSample]) -> Int? { s.reversed().compactMap(\.maxConnections).first { $0 > 0 } }

    /// Cache hit ratio in percent between consecutive samples. A counter that went backwards (a restart or a statistics reset), a long gap
    /// and too little traffic produce no point: a made-up value would be worse than a hole.
    static func cacheHit(_ s: [MetricSample]) -> [Point] {
        var items: [(Date, Double)] = []
        var prev: MetricSample?
        for x in s {
            defer { prev = x }
            guard let p = prev, let h0 = p.cacheHits, let r0 = p.cacheReads, let h1 = x.cacheHits, let r1 = x.cacheReads,
                  x.time.timeIntervalSince(p.time) <= gap else { continue }
            let dh = h1 - h0, dr = r1 - r0
            guard dh >= 0, dr >= 0, dh + dr >= minCacheTraffic else { continue }
            items.append((x.time, 100 * Double(dh) / Double(dh + dr)))
        }
        return segmented(items)
    }

    // MARK: trend

    enum Trend: Equatable { case notEnough, steady, rising, falling }

    /// Compares the first third with the last third of what is shown. Needs at least six points. `minChange` is the smallest move that counts
    /// (an absolute amount, e.g. 5 connections or 2 percentage points) on top of `relative` (15 %).
    static func trend(_ points: [Point], minChange: Double, relative: Double = 0.15) -> (trend: Trend, from: Double?, to: Double?) {
        guard points.count >= 6 else { return (.notEnough, nil, nil) }
        let n = points.count / 3
        func median(_ xs: ArraySlice<Point>) -> Double {
            let v = xs.map(\.value).sorted()
            return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
        }
        let a = median(points.prefix(n)), b = median(points.suffix(n))
        let move = b - a
        guard abs(move) >= minChange, abs(move) >= relative * max(abs(a), 1) else { return (.steady, a, b) }
        return (move > 0 ? .rising : .falling, a, b)
    }
}

// MARK: - The store

/// One file with every database's samples. Only this phone: the folder is the app's own, excluded from backups.
@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    static let enabledKey = "historyEnabled"
    static func enabled(_ d: UserDefaults = .standard) -> Bool { d.object(forKey: enabledKey) as? Bool ?? true }

    @Published private(set) var revision = 0               // views redraw when it changes
    private var data: [String: [MetricSample]] = [:]
    private let url: URL?
    private let minSpacing: TimeInterval
    private let defaults: UserDefaults
    private let writer = DispatchQueue(label: "history.writer", qos: .utility)     // one at a time: two saves must not finish out of order

    init(url: URL? = HistoryStore.defaultURL(), defaults: UserDefaults = .standard, minSpacing: TimeInterval? = nil) {
        self.url = url
        self.defaults = defaults
        #if DEBUG
        let override = defaults.double(forKey: "historySpacing")         // UI tests: samples seconds apart instead of a minute
        self.minSpacing = minSpacing ?? (override > 0 ? override : History.minSpacing)
        #else
        self.minSpacing = minSpacing ?? History.minSpacing
        #endif
        load()
    }

    nonisolated static func defaultURL() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("history.json")
    }

    func samples(_ id: UUID) -> [MetricSample] { data[id.uuidString] ?? [] }
    var sampleCount: Int { data.values.reduce(0) { $0 + $1.count } }

    /// The size of the file, for the Settings line.
    var fileBytes: Int {
        guard let url, let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? Int) ?? 0
    }

    func isDue(_ id: UUID, now: Date = Date()) -> Bool {
        HistoryStore.enabled(defaults) && History.isDue(last: data[id.uuidString]?.last?.time, now: now, minSpacing: minSpacing)
    }

    func record(_ sample: MetricSample, for id: UUID) {
        guard HistoryStore.enabled(defaults) else { return }
        let before = data[id.uuidString] ?? []
        let after = History.appending(sample, to: before, minSpacing: minSpacing)
        guard after != before else { return }
        data[id.uuidString] = after
        revision += 1
        save()
    }

    /// Forget one database's history (it was deleted) or all of it.
    func remove(_ id: UUID) { if data.removeValue(forKey: id.uuidString) != nil { revision += 1; save() } }
    func clear() { data = [:]; revision += 1; save() }

    /// Forget the history of databases that are no longer saved.
    func keepOnly(_ ids: Set<UUID>) {
        let keep = Set(ids.map(\.uuidString))
        let drop = data.keys.filter { !keep.contains($0) }
        guard !drop.isEmpty else { return }
        for k in drop { data[k] = nil }
        revision += 1
        save()
    }

    // MARK: file

    private func load() {
        guard let url, let raw = try? Data(contentsOf: url) else { return }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        data = (try? d.decode([String: [MetricSample]].self, from: raw)) ?? [:]       // a damaged file is a fresh start, never a crash
    }

    private func save() {
        guard let url else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        guard let raw = try? e.encode(data) else { return }
        writer.async {
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}
