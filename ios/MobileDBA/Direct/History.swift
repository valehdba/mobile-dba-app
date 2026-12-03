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
    var sizeBytes: Int64?        // F31: the total size of the databases; goes to the 60-day size series, not the 24-hour charts
    var sizeWholeServer: Bool?   // false: only the database the phone connects to could be sized
    var walBytes: Int64?         // F41: the WAL position in bytes (it only grows): the change between two samples is the WAL written
    var xidAge: Int64?           // F37: the oldest transaction ID age of any database (age(datfrozenxid)); goes to the 60-day series
    var deadlocks: Int64?        // F68: the cumulative deadlock counter of all databases: the change between two samples is the deadlocks that happened

    private enum CodingKeys: String, CodingKey { case time = "t", connections = "c", maxConnections = "m", waiting = "w", cacheHits = "h", cacheReads = "r", sizeBytes = "b", sizeWholeServer = "a", xidAge = "x", walBytes = "l", deadlocks = "k" }
}

enum History {
    /// F68: deadlocks that happened between the first and the last sample (the counter only grows; a drop means the server or its statistics were reset, and what
    /// the counter then shows counts as new). Samples without the counter are skipped.
    static func deadlocks(in samples: [MetricSample]) -> Int64 {
        var total: Int64 = 0, previous: Int64?
        for v in samples.compactMap(\.deadlocks) {
            if let p = previous { total += v >= p ? v - p : v }
            previous = v
        }
        return total
    }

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
    /// WAL written, in MiB per minute, between consecutive samples. A position that went backwards (a restored or promoted server) and a long gap give no point.
    static func walRate(_ s: [MetricSample]) -> [Point] {
        var items: [(Date, Double)] = []
        var prev: MetricSample?
        for x in s {
            defer { prev = x }
            guard let p = prev, let a = p.walBytes, let b = x.walBytes, b >= a else { continue }
            let dt = x.time.timeIntervalSince(p.time)
            guard dt >= 10, dt <= gap else { continue }
            items.append((x.time, Double(b - a) / 1_048_576 / (dt / 60)))
        }
        return segmented(items)
    }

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
    private var sizes: [String: [SizePoint]] = [:]            // F31: the size of the databases, one point about every half hour, 60 days
    private var xids: [String: [SizePoint]] = [:]             // F37: the oldest transaction ID age, in the same shape (bytes holds the age)
    private let xidURL: URL?
    private let url: URL?
    private let sizeURL: URL?
    private let sizeSpacing: TimeInterval
    private let minSpacing: TimeInterval
    private let defaults: UserDefaults
    private let writer = DispatchQueue(label: "history.writer", qos: .utility)     // one at a time: two saves must not finish out of order

    init(url: URL? = HistoryStore.defaultURL(), defaults: UserDefaults = .standard, minSpacing: TimeInterval? = nil) {
        self.url = url
        self.sizeURL = url.map { $0.deletingLastPathComponent().appendingPathComponent($0.deletingPathExtension().lastPathComponent + "-size.json") }
        self.xidURL = url.map { $0.deletingLastPathComponent().appendingPathComponent($0.deletingPathExtension().lastPathComponent + "-xid.json") }
        self.defaults = defaults
        #if DEBUG
        let override = defaults.double(forKey: "historySpacing")         // UI tests: samples seconds apart instead of a minute
        self.minSpacing = minSpacing ?? (override > 0 ? override : History.minSpacing)
        self.sizeSpacing = defaults.double(forKey: "sizeSpacing") > 0 ? defaults.double(forKey: "sizeSpacing") : SizeSeries.minSpacing
        #else
        self.minSpacing = minSpacing ?? History.minSpacing
        self.sizeSpacing = SizeSeries.minSpacing
        #endif
        load()
    }

    nonisolated static func defaultURL() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("history.json")
    }

    func samples(_ id: UUID) -> [MetricSample] { data[id.uuidString] ?? [] }
    func sizePoints(_ id: UUID) -> [SizePoint] { sizes[id.uuidString] ?? [] }
    func xidPoints(_ id: UUID) -> [SizePoint] { xids[id.uuidString] ?? [] }
    var sampleCount: Int { data.values.reduce(0) { $0 + $1.count } }
    var sizePointCount: Int { sizes.values.reduce(0) { $0 + $1.count } }

    /// The size of the files, for the Settings line.
    var fileBytes: Int {
        [url, sizeURL, xidURL].compactMap { $0 }.reduce(0) { total, u in
            total + (((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int) ?? 0)
        }
    }

    #if DEBUG
    /// UI tests: replaces the series with five days of steady growth (from 20 GiB) that never happened, ending where the newest real reading was.
    func seedSizesForTesting(_ id: UUID, perDayBytes: Double) {
        guard let last = sizes[id.uuidString]?.last else { return }
        let base: Int64 = 20 * 1_073_741_824
        sizes[id.uuidString] = stride(from: 20, through: 0, by: -1).map { k in
            let age = Double(k) * 6 * 3600
            return SizePoint(time: last.time.addingTimeInterval(-age), bytes: base + Int64(perDayBytes * (5 * 86_400 - age) / 86_400))
        }
        revision += 1
        saveSizes()
    }
    #endif

    /// F37: when the oldest transaction ID age reaches the wraparound limit at the current pace.
    func xidForecast(_ db: DirectDatabase, now: Date = Date()) -> SpaceForecast {
        SpaceForecast.estimate(xidPoints(db.id), capacityBytes: XIDForecast.wraparoundLimit, now: now, flat: XIDForecast.flatPerDay, suddenMin: XIDForecast.suddenMin)
    }

    /// F31: this database's forecast, judged by its own limits.
    func forecast(_ db: DirectDatabase, now: Date = Date()) -> SpaceForecast {
        let l = db.limits.clamped
        return SpaceForecast.estimate(sizePoints(db.id), capacityBytes: l.spaceGiB > 0 ? Int64(l.spaceGiB) * 1_073_741_824 : nil, now: now)
    }

    /// The status with the forecast's finding added (when a space limit is set and the growth says it will run out soon).
    func withForecast(_ status: DatabaseStatus, for db: DirectDatabase, now: Date = Date()) -> DatabaseStatus {
        guard db.kind == .postgres, case .checked = status.kind else { return status }
        var extra: [HealthIssue] = db.limits.spaceGiB > 0 ? SpaceForecast.issues(forecast(db, now: now), limits: db.limits) : []
        extra += XIDForecast.issues(xidForecast(db, now: now), limits: db.limits)          // F37
        let dl = History.deadlocks(in: samples(db.id).filter { now.timeIntervalSince($0.time) <= History.window })          // F68
        if dl > 0 {
            extra.append(HealthIssue(severity: dl >= 20 ? .critical : .warning,
                                     text: "\(dl) deadlock\(dl == 1 ? "" : "s") in the last 24 hours: two sessions waited for each other and one was cancelled. The server log has the statements (Databases shows the total)."))
        }
        guard !extra.isEmpty else { return status }
        var s = status
        s.issues = (s.issues + extra).sorted { $0.severity > $1.severity }
        return s
    }

    func isDue(_ id: UUID, now: Date = Date()) -> Bool {
        HistoryStore.enabled(defaults) && History.isDue(last: data[id.uuidString]?.last?.time, now: now, minSpacing: minSpacing)
    }

    func record(_ sample: MetricSample, for id: UUID) {
        guard HistoryStore.enabled(defaults) else { return }
        if let bytes = sample.sizeBytes {
            let before = sizes[id.uuidString] ?? []
            let after = SizeSeries.appending(SizePoint(time: sample.time, bytes: bytes, wholeServer: sample.sizeWholeServer ?? true), to: before, minSpacing: sizeSpacing)
            if after != before { sizes[id.uuidString] = after; revision += 1; saveSizes() }
        }
        if let age = sample.xidAge {
            let before = xids[id.uuidString] ?? []
            let after = SizeSeries.appending(SizePoint(time: sample.time, bytes: age), to: before, minSpacing: sizeSpacing)
            if after != before { xids[id.uuidString] = after; revision += 1; saveXids() }
        }
        let before = data[id.uuidString] ?? []
        let after = History.appending(sample, to: before, minSpacing: minSpacing)
        guard after != before else { return }
        data[id.uuidString] = after
        revision += 1
        save()
    }

    /// Forget one database's history (it was deleted) or all of it.
    func remove(_ id: UUID) {
        let a = data.removeValue(forKey: id.uuidString) != nil, b = sizes.removeValue(forKey: id.uuidString) != nil, c = xids.removeValue(forKey: id.uuidString) != nil
        if a || b || c { revision += 1; save(); saveSizes(); saveXids() }
    }
    func clear() { data = [:]; sizes = [:]; xids = [:]; revision += 1; save(); saveSizes(); saveXids() }

    /// Forget the history of databases that are no longer saved.
    func keepOnly(_ ids: Set<UUID>) {
        let keep = Set(ids.map(\.uuidString))
        let drop = data.keys.filter { !keep.contains($0) }
        let dropSizes = sizes.keys.filter { !keep.contains($0) }, dropXids = xids.keys.filter { !keep.contains($0) }
        guard !drop.isEmpty || !dropSizes.isEmpty || !dropXids.isEmpty else { return }
        for k in drop { data[k] = nil }
        for k in dropSizes { sizes[k] = nil }
        for k in dropXids { xids[k] = nil }
        revision += 1
        save(); saveSizes(); saveXids()
    }

    // MARK: file

    private func load() {
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        if let sizeURL, let raw = try? Data(contentsOf: sizeURL) { sizes = (try? d.decode([String: [SizePoint]].self, from: raw)) ?? [:] }
        if let xidURL, let raw = try? Data(contentsOf: xidURL) { xids = (try? d.decode([String: [SizePoint]].self, from: raw)) ?? [:] }
        guard let url, let raw = try? Data(contentsOf: url) else { return }
        data = (try? d.decode([String: [MetricSample]].self, from: raw)) ?? [:]       // a damaged file is a fresh start, never a crash
    }

    private func saveXids() {
        guard let xidURL else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        guard let raw = try? e.encode(xids) else { return }
        writer.async {
            try? raw.write(to: xidURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = xidURL
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }

    private func saveSizes() {
        guard let sizeURL else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        guard let raw = try? e.encode(sizes) else { return }
        writer.async {
            try? raw.write(to: sizeURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = sizeURL
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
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
