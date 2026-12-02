import Foundation
import PostgresNIO

// F44: what changed in the workload. Top SQL shows the statements that cost the most since the counters were last reset; this keeps a few snapshots of
// those counters on the phone and compares NOW with an earlier one, so the answers are about a WINDOW: which statements got slower, which new ones are
// expensive, and where the last day's time actually went.
//
// What a snapshot holds: for each of the 300 statements that cost the most, its id, the first 160 characters of its text as pg_stat_statements stores it
// (constants are already replaced by $1, $2: no values), its calls, its total time and its rows. Kept in one file in the app's folder, not in backups, never sent
// anywhere, at most 8 snapshots at least 3 hours apart for 14 days per database; switched off or cleared in Settings.
//
// What it will not claim: a statement absent from an earlier snapshot that was already full (300 statements) may simply have been below the cut, so it is not
// called new; if the statistics were reset in between there is nothing to compare and it says so.

struct QueryStat: Codable, Equatable, Sendable {
    var id: String
    var text: String
    var calls: Int64
    var totalMs: Double
    var rows: Int64

    private enum CodingKeys: String, CodingKey { case id = "i", text = "t", calls = "c", totalMs = "m", rows = "r" }
}

struct QuerySnapshot: Codable, Equatable, Sendable {
    var time: Date
    var statsReset: Date?
    var stats: [QueryStat]
    var capped: Bool                 // the list was cut at `capacity`: a statement not in it may exist below the cut

    static let capacity = 300
    private enum CodingKeys: String, CodingKey { case time = "t", statsReset = "x", stats = "s", capped = "k" }
}

enum QueryChanges {
    static let minCalls: Int64 = 20
    static let slowerFactor = 2.0
    static let slowerMinGapMs = 5.0
    static let heavyMinMs = 1_000.0
    static let heavyMinShare = 0.05

    struct Change: Identifiable, Equatable {
        enum Kind: String { case slower, new, time }
        let id: String
        let text: String
        let kind: Kind
        let windowCalls: Int64
        let windowTotalMs: Double
        let baseMeanMs: Double?
        let share: Double                 // of all the time spent in the window
        var windowMeanMs: Double { windowCalls > 0 ? windowTotalMs / Double(windowCalls) : 0 }
        var factor: Double? { baseMeanMs.flatMap { $0 > 0 ? windowMeanMs / $0 : nil } }
    }

    struct Result: Equatable {
        let windowSeconds: Double
        let statisticsReset: Bool
        let slower: [Change]
        let new: [Change]
        let top: [Change]
        let totalMs: Double
        let compared: Int
    }

    static func compare(now: QuerySnapshot, base: QuerySnapshot) -> Result {
        let window = max(0, now.time.timeIntervalSince(base.time))
        // reset in between: nothing to compare
        let baseByID = Dictionary(uniqueKeysWithValues: base.stats.map { ($0.id, $0) })
        let nowByID = Dictionary(uniqueKeysWithValues: now.stats.map { ($0.id, $0) })
        let backwards = now.stats.filter { n in baseByID[n.id].map { n.calls < $0.calls } ?? false }.count
        let resetByTime = (now.statsReset != nil && base.statsReset != nil && now.statsReset != base.statsReset) || ((now.statsReset ?? .distantPast) > base.time)
        let resetByCounters = !base.stats.isEmpty && Double(backwards) / Double(max(1, base.stats.filter { nowByID[$0.id] != nil }.count)) > 0.2
        if resetByTime || resetByCounters {
            return Result(windowSeconds: window, statisticsReset: true, slower: [], new: [], top: [], totalMs: 0, compared: 0)
        }

        struct Window { let stat: QueryStat; let calls: Int64; let totalMs: Double; let base: QueryStat? }
        var windows: [Window] = []
        for n in now.stats {
            if let b = baseByID[n.id] {
                let dc = n.calls - b.calls, dt = n.totalMs - b.totalMs
                if dc > 0, dt >= 0 { windows.append(Window(stat: n, calls: dc, totalMs: dt, base: b)) }
            } else if !base.capped {
                windows.append(Window(stat: n, calls: n.calls, totalMs: n.totalMs, base: nil))        // really new: the earlier list was complete
            }
        }
        let total = windows.map(\.totalMs).reduce(0, +)
        func share(_ ms: Double) -> Double { total > 0 ? ms / total : 0 }

        var slower: [Change] = [], new: [Change] = []
        for w in windows {
            if let b = w.base {
                guard b.calls >= minCalls, w.calls >= minCalls, b.totalMs > 0 else { continue }
                let baseMean = b.totalMs / Double(b.calls), windowMean = w.totalMs / Double(w.calls)
                if windowMean >= baseMean * slowerFactor, windowMean - baseMean >= slowerMinGapMs {
                    slower.append(Change(id: w.stat.id, text: w.stat.text, kind: .slower, windowCalls: w.calls, windowTotalMs: w.totalMs, baseMeanMs: baseMean, share: share(w.totalMs)))
                }
            } else if w.totalMs >= max(heavyMinMs, heavyMinShare * total) {
                new.append(Change(id: w.stat.id, text: w.stat.text, kind: .new, windowCalls: w.calls, windowTotalMs: w.totalMs, baseMeanMs: nil, share: share(w.totalMs)))
            }
        }
        let top = windows.sorted { $0.totalMs > $1.totalMs }.prefix(10).map {
            Change(id: $0.stat.id, text: $0.stat.text, kind: .time, windowCalls: $0.calls, windowTotalMs: $0.totalMs, baseMeanMs: $0.base.map { $0.calls > 0 ? $0.totalMs / Double($0.calls) : 0 }, share: share($0.totalMs))
        }
        return Result(windowSeconds: window, statisticsReset: false, slower: slower.sorted { ($0.factor ?? 0) * $0.windowTotalMs > ($1.factor ?? 0) * $1.windowTotalMs }.prefix(10).map { $0 },
                      new: new.sorted { $0.windowTotalMs > $1.windowTotalMs }.prefix(10).map { $0 }, top: Array(top), totalMs: total, compared: windows.count)
    }

    static func ms(_ v: Double) -> String {
        v >= 60_000 ? String(format: "%.1f min", v / 60_000) : (v >= 1_000 ? String(format: "%.1f s", v / 1_000) : (v >= 10 ? String(format: "%.0f ms", v) : String(format: "%.2f ms", v)))
    }
}

/// The snapshots, on this phone only.
@MainActor
final class QuerySnapshotStore: ObservableObject {
    static let shared = QuerySnapshotStore()
    static let enabledKey = "querySnapshotsEnabled"
    static func enabled(_ d: UserDefaults = .standard) -> Bool { d.object(forKey: enabledKey) as? Bool ?? true }
    static let minSpacing: TimeInterval = 3 * 3600
    static let maxSnapshots = 8
    static let maxAge: TimeInterval = 14 * 86_400

    @Published private(set) var revision = 0
    private var data: [String: [QuerySnapshot]] = [:]
    private let url: URL?
    private let defaults: UserDefaults
    private let spacing: TimeInterval
    private let writer = DispatchQueue(label: "querysnapshots.writer", qos: .utility)

    init(url: URL? = QuerySnapshotStore.defaultURL(), defaults: UserDefaults = .standard, spacing: TimeInterval = QuerySnapshotStore.minSpacing) {
        self.url = url; self.defaults = defaults; self.spacing = spacing
        if let url, let raw = try? Data(contentsOf: url) {
            let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
            data = (try? d.decode([String: [QuerySnapshot]].self, from: raw)) ?? [:]          // a damaged file is a fresh start
        }
    }

    nonisolated static func defaultURL() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("query-snapshots.json")
    }

    func snapshots(_ id: UUID) -> [QuerySnapshot] { data[id.uuidString] ?? [] }
    var count: Int { data.values.reduce(0) { $0 + $1.count } }
    var fileBytes: Int { url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int } ?? 0 }

    func isDue(_ id: UUID, now: Date = Date()) -> Bool {
        guard QuerySnapshotStore.enabled(defaults) else { return false }
        guard let last = data[id.uuidString]?.last else { return true }
        return now.timeIntervalSince(last.time) >= spacing || now < last.time
    }

    /// Keeps it unless it is too close to the last one; forgets what is too old or beyond the count.
    @discardableResult
    func record(_ s: QuerySnapshot, for id: UUID, force: Bool = false) -> Bool {
        guard QuerySnapshotStore.enabled(defaults) else { return false }
        var list = data[id.uuidString] ?? []
        if !force, let last = list.last, s.time >= last.time, s.time.timeIntervalSince(last.time) < spacing { return false }
        list.append(s)
        list.sort { $0.time < $1.time }
        list.removeAll { $0.time < s.time.addingTimeInterval(-QuerySnapshotStore.maxAge) }
        if list.count > QuerySnapshotStore.maxSnapshots { list.removeFirst(list.count - QuerySnapshotStore.maxSnapshots) }
        data[id.uuidString] = list
        revision += 1; save()
        return true
    }

    #if DEBUG
    /// UI tests: the only snapshot there is becomes this one (a day old, say).
    func replaceOnlyForTesting(_ id: UUID, with s: QuerySnapshot) { data[id.uuidString] = [s]; revision += 1; save() }
    #endif

    func remove(_ id: UUID) { if data.removeValue(forKey: id.uuidString) != nil { revision += 1; save() } }
    func clear() { data = [:]; revision += 1; save() }
    func keepOnly(_ ids: Set<UUID>) {
        let keep = Set(ids.map(\.uuidString)); let drop = data.keys.filter { !keep.contains($0) }
        guard !drop.isEmpty else { return }
        for k in drop { data[k] = nil }
        revision += 1; save()
    }

    /// The snapshot to compare with: the oldest one that is at least `hours` old, else the oldest there is.
    static func baseline(in list: [QuerySnapshot], olderThanHours hours: Double, now: Date = Date()) -> QuerySnapshot? {
        let candidates = list.filter { now.timeIntervalSince($0.time) >= hours * 3600 }
        return candidates.last ?? list.first
    }

    private func save() {
        guard let url else { return }
        let snapshot = data
        writer.async {
            let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
            guard let raw = try? e.encode(snapshot) else { return }
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? u.setResourceValues(v)
        }
    }
}

extension PostgresDirect {
    /// Where pg_stat_statements is and whether it can be read, or the reason it cannot (the same reasons as Top SQL).
    static func statementsSource(_ conn: PostgresConnection) async throws -> (view: String, info: String) {
        let name = try await rows(conn, "SELECT current_database() AS d").first!["d"].decode(String.self)
        guard let ext = try await rows(conn, "SELECT n.nspname::text AS schema, e.extversion::text AS version FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pg_stat_statements'").first else {
            throw BackendError.invalid("pg_stat_statements is not installed in database '\(name)'. Run CREATE EXTENSION pg_stat_statements; there (and add it to shared_preload_libraries, then restart, if it is not loaded yet).")
        }
        let schema = try ext["schema"].decode(String.self), version = try ext["version"].decode(String.self)
        if PGExtensionVersion.isOlder(version, than: "1.8") {
            throw BackendError.invalid("pg_stat_statements is installed at version \(version), older than this server needs (1.8 or newer). Run: ALTER EXTENSION pg_stat_statements UPDATE; as a superuser in database '\(name)'.")
        }
        return ("\(RoleAdmin.quoteIdent(schema)).pg_stat_statements", "\(RoleAdmin.quoteIdent(schema)).pg_stat_statements_info")
    }

    static func querySnapshot(_ db: DirectDatabase, password: String) async throws -> QuerySnapshot {
        try await withConnection(db, password: password) { conn in
            let src = try await statementsSource(conn)
            let result: [PostgresRandomAccessRow]
            do {
                result = try await rows(conn, """
                SELECT queryid::text AS id, left(regexp_replace(query, '\\s+', ' ', 'g'), 160) AS text, calls::int8 AS calls, total_exec_time::float8 AS total, rows::int8 AS rows
                  FROM \(src.view) WHERE queryid IS NOT NULL AND query !~ '\(monitoringRegex)' ORDER BY total_exec_time DESC LIMIT \(QuerySnapshot.capacity)
                """)
            } catch {
                if (error as? PSQLError)?.serverInfo?[.sqlState] == "55000" { throw BackendError.invalid("pg_stat_statements is installed but not loaded. Add it to shared_preload_libraries and restart PostgreSQL.") }
                throw error
            }
            let stats = result.compactMap { r -> QueryStat? in
                guard let id = try? r["id"].decode(String.self), let calls = try? r["calls"].decode(Int64.self), let total = try? r["total"].decode(Double.self) else { return nil }
                return QueryStat(id: id, text: (try? r["text"].decode(String.self)) ?? "", calls: calls, totalMs: total, rows: (try? r["rows"].decode(Int64.self)) ?? 0)
            }
            let reset = (try? await rows(conn, "SELECT stats_reset AS r FROM \(src.info)").first?["r"].decode(Date?.self)) ?? nil
            return QuerySnapshot(time: Date(), statsReset: reset, stats: stats, capped: stats.count >= QuerySnapshot.capacity)
        }
    }
}
