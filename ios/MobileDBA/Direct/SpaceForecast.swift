import Foundation

// F31: how fast the databases grow, and when the space runs out. Pure logic here; the numbers come from `metricSample` (the total size of the databases,
// recorded about every half hour, kept 60 days on the phone) and the screen is the Space card of the History screen.
//
// What this can and cannot say is stated in the UI: the size of the databases is not the disk (WAL, logs, other files and other programs use the same
// disk), so the user says how much space the databases may use and the forecast is about that figure. Growth is measured robustly (the median of the
// slopes between pairs of points), so a purge or a one-off load does not make a wild forecast, and the answer is a RANGE, never a single date.

struct SizePoint: Codable, Equatable, Sendable {
    var time: Date
    var bytes: Int64
    var wholeServer = true               // false: only the database the phone connects to could be measured (no right to size the others)

    private enum CodingKeys: String, CodingKey { case time = "t", bytes = "b", wholeServer = "a" }
    init(time: Date, bytes: Int64, wholeServer: Bool = true) { self.time = time; self.bytes = bytes; self.wholeServer = wholeServer }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = try c.decode(Date.self, forKey: .time)
        bytes = try c.decode(Int64.self, forKey: .bytes)
        wholeServer = try c.decodeIfPresent(Bool.self, forKey: .wholeServer) ?? true
    }
}

enum SizeSeries {
    static let window: TimeInterval = 60 * 24 * 3600
    static let minSpacing: TimeInterval = 30 * 60
    static let maxPoints = 2_900            // 60 days at one every half hour, with room

    /// Adds a point: dropped when too close to the previous one; anything older than the window or beyond the cap is forgotten.
    static func appending(_ p: SizePoint, to list: [SizePoint], minSpacing: TimeInterval = SizeSeries.minSpacing) -> [SizePoint] {
        guard p.bytes >= 0 else { return list }
        var out = list
        if let last = out.last, p.time >= last.time, p.time.timeIntervalSince(last.time) < minSpacing { return list }
        out.append(p)
        out.sort { $0.time < $1.time }
        let cutoff = p.time.addingTimeInterval(-window)
        out.removeAll { $0.time < cutoff }
        if out.count > maxPoints { out.removeFirst(out.count - maxPoints) }
        return out
    }
}

struct SpaceForecast: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case notEnough(String)           // why: too few points, or too short a stretch of time
        case notGrowing                  // flat, or shrinking
        case growing
        case overCapacity                // already at or above the space the user said the databases may use
    }

    let state: State
    let currentBytes: Int64?
    let perDay: Double                   // median growth, bytes per day (negative: shrinking)
    let perDayLow: Double                // the slower and the faster end of what was seen (the quartiles of the pairwise slopes)
    let perDayHigh: Double
    let spanDays: Double
    let points: Int
    let daysLeft: Double?                // at the median growth
    let daysLeftFast: Double?            // at the faster end: the soonest it plausibly runs out
    let daysLeftSlow: Double?            // at the slower end; nil: not growing at that pace, so no date

    static let minPoints = 8
    static let minSpan: TimeInterval = 6 * 3600
    static let lookback: TimeInterval = 14 * 24 * 3600
    static let flatPerDay: Double = 1_048_576          // under 1 MiB a day is "not growing"
    static let suddenChange = 0.10                     // a change of more than this between two readings restarts the measurement ...
    static let suddenMinBytes: Double = 100 * 1_048_576    // ... if it is also at least this big

    /// `flat` and `suddenMin` are in the unit of the readings (bytes for sizes; transaction IDs for F37 use much smaller values).
    static func estimate(_ all: [SizePoint], capacityBytes: Int64?, now: Date = Date(), flat: Double = SpaceForecast.flatPerDay, suddenMin: Double = SpaceForecast.suddenMinBytes) -> SpaceForecast {
        let from = now.addingTimeInterval(-lookback)
        var pts = all.filter { $0.time >= from && $0.time <= now.addingTimeInterval(60) }.sorted { $0.time < $1.time }
        // A sudden change (a purge, a restore, a big load: more than 10 % between two readings) is not growth. The pace is measured again from there.
        var restarted = false
        if pts.count > 1, let cut = (1 ..< pts.count).last(where: { i in
            let a = Double(pts[i - 1].bytes), b = Double(pts[i].bytes)
            return a > 0 && abs(b - a) / a > suddenChange && abs(b - a) > suddenMin
        }) { pts = Array(pts[cut...]); restarted = true }
        func blank(_ why: String) -> SpaceForecast {
            SpaceForecast(state: .notEnough(why), currentBytes: pts.last?.bytes, perDay: 0, perDayLow: 0, perDayHigh: 0, spanDays: 0, points: pts.count,
                          daysLeft: nil, daysLeftFast: nil, daysLeftSlow: nil)
        }
        guard let first = pts.first, let last = pts.last else { return blank("No size has been recorded yet.") }
        let span = last.time.timeIntervalSince(first.time)
        guard pts.count >= minPoints else {
            if restarted { return blank("The size changed suddenly (a purge, a restore or a big load), so the pace is being measured again: \(pts.count) of the \(minPoints) readings needed so far.") }
            return blank("Only \(pts.count) of the \(minPoints) size readings needed so far. The app records one about every half hour while it is open or gets background time.")
        }
        guard span >= minSpan else { return blank("The readings cover less than 6 hours so far.") }

        // pairwise slopes (bytes per day) between readings at least an hour apart; at most about 120 readings are used
        let step = max(1, pts.count / 120)
        let use = stride(from: 0, to: pts.count, by: step).map { pts[$0] }
        var slopes: [Double] = []
        for i in 0 ..< use.count {
            for j in (i + 1) ..< use.count {
                let dt = use[j].time.timeIntervalSince(use[i].time)
                if dt >= 3600 { slopes.append(Double(use[j].bytes - use[i].bytes) / (dt / 86_400)) }
            }
        }
        guard !slopes.isEmpty else { return blank("The readings are too close together to tell a pace.") }
        slopes.sort()
        func q(_ p: Double) -> Double {
            let pos = p * Double(slopes.count - 1)
            let lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
            return slopes[lo] + (slopes[hi] - slopes[lo]) * (pos - Double(lo))
        }
        let median = q(0.5), low = q(0.25), high = q(0.75)
        let current = last.bytes

        var left: Double?, fast: Double?, slow: Double?
        var state: State = median >= flat ? .growing : .notGrowing
        if let cap = capacityBytes, cap > 0 {
            if current >= cap { state = .overCapacity }
            else if state == .growing {
                let room = Double(cap - current)
                left = room / median
                fast = high >= flat ? room / high : nil
                slow = low >= flat ? room / low : nil
            }
        }
        return SpaceForecast(state: state, currentBytes: current, perDay: median, perDayLow: low, perDayHigh: high,
                             spanDays: span / 86_400, points: pts.count, daysLeft: left, daysLeftFast: fast, daysLeftSlow: slow)
    }

    // MARK: words

    static func days(_ d: Double) -> String {
        if d < 1 { return "less than a day" }
        let n = Int(d.rounded(.down))
        return n == 1 ? "1 day" : "\(n) days"
    }

    /// "Grows about 2.1 GiB a day (1.8 to 2.6)".
    var growthSentence: String? {
        switch state {
        case .notEnough: return nil
        case .notGrowing: return perDay < -Self.flatPerDay ? "Shrinking: about \(formatBytes(Int64(-perDay))) less a day." : "Not growing."
        case .growing, .overCapacity:
            let lo = max(0, perDayLow), hi = max(perDayHigh, perDay)
            let mid = formatBytes(Int64(perDay)), l = formatBytes(Int64(lo)), h = formatBytes(Int64(hi))
            return "Grows about \(mid) a day" + (l == h || hi - lo < 0.02 * abs(perDay) ? "." : " (\(l) to \(h)).")
        }
    }

    /// The forecast as one honest sentence, or nil when there is no capacity or no growth to talk about.
    var runOutSentence: String? {
        switch state {
        case .overCapacity: return "The databases already use as much as the space you set."
        case .growing:
            guard let left = daysLeft else { return nil }
            var s = "At this pace the space runs out in about \(Self.days(left))"
            if let f = daysLeftFast, let sl = daysLeftSlow, Int(f) != Int(sl) { s += " (between \(Self.days(f)) and \(Self.days(sl)))" }
            else if let f = daysLeftFast, daysLeftSlow == nil { s += " (as soon as \(Self.days(f)))" }
            return s + "."
        default: return nil
        }
    }

    /// For the status dot and the alerts: warns when the space runs out sooner than this database's own limits say.
    static func issues(_ f: SpaceForecast, limits: AlertLimits) -> [HealthIssue] {
        let l = limits.clamped
        guard l.spaceGiB > 0 else { return [] }
        switch f.state {
        case .overCapacity:
            return [HealthIssue(severity: .critical, text: "The databases use more than the \(l.spaceGiB) GiB you set aside for them.")]
        case .growing:
            guard let left = f.daysLeft else { return [] }
            guard left < Double(l.forecastWarnDays) else { return [] }
            let text = "At the current growth (about \(formatBytes(Int64(f.perDay))) a day) the \(l.spaceGiB) GiB set aside for the databases runs out in about \(days(left))."
            return [HealthIssue(severity: left < Double(l.forecastCriticalDays) ? .critical : .warning, text: text)]
        default: return []
        }
    }
}
