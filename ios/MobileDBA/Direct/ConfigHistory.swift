import Foundation

// F63: what changed in the server's configuration between two looks. Whenever the Configuration screen is opened (or a database report is run) the settings that
// differ from the default are remembered on the phone, as a state: since when it was seen, and the last time it was seen unchanged. The next look compares:
// a setting that was added, one that went back to the default, one whose value changed. It answers "who touched max_connections?" with "between Tuesday and
// Friday", not with a name: the server does not tell. Only settings changed from the default are kept, secrets and host-specific ones are left out, and a
// list too short to be real (a failed read) is never recorded, so a bad read cannot look like "everything went back to default".

struct ConfigState: Codable, Equatable {
    var since: Date
    var lastSeen: Date
    var values: [String: String]        // setting -> value as postgresql.conf writes it
}

struct ConfigChange: Identifiable, Equatable {
    let name: String
    let old: String?                    // nil: it was at its default
    let new: String?                    // nil: it is back at its default
    var id: String { name }
    var text: String {
        switch (old, new) {
        case let (o?, n?): return "\(name): \(o) → \(n)"
        case let (nil, n?): return "\(name) set to \(n) (was the default)"
        case let (o?, nil): return "\(name) back to the default (was \(o))"
        default: return name
        }
    }
}

enum ConfigHistoryRules {
    /// Where a value came from when it is not the server's configuration: what a driver or a session set (a connection's DateStyle, extra_float_digits, a SET) is not a change of the server.
    static let clientSources: Set<String> = ["client", "session", "interactive", "test", "default", "override"]
    static let minSettings = 100            // a real pg_settings has several hundred rows
    static let maxStates = 20
    static let maxAgeDays = 180

    /// The part of the settings worth remembering.
    static func values(_ list: [PGSetting]) -> [String: String]? {
        guard list.count >= minSettings, list.contains(where: { $0.value != nil }) else { return nil }
        var out: [String: String] = [:]
        for s in list where s.changedFromDefault && !s.isSensitive && !PGSettingFormat.hostSpecific.contains(s.name) && !clientSources.contains(s.source) {
            if let v = s.value { out[s.name] = PGSettingFormat.display(v, unit: s.unit) }
        }
        return out
    }

    static func compare(old: [String: String], new: [String: String]) -> [ConfigChange] {
        Set(old.keys).union(new.keys).sorted().compactMap { k in old[k] == new[k] ? nil : ConfigChange(name: k, old: old[k], new: new[k]) }
    }

    /// The new state list: an unchanged state is only touched (lastSeen), a different one is added; old and surplus states are dropped.
    static func recording(_ values: [String: String], into states: [ConfigState], now: Date) -> [ConfigState] {
        var list = states
        if var last = list.last, last.values == values {
            last.lastSeen = max(last.lastSeen, now); list[list.count - 1] = last
        } else {
            list.append(ConfigState(since: now, lastSeen: now, values: values))
        }
        let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
        list = list.enumerated().filter { $0.offset == list.count - 1 || $0.element.lastSeen >= cutoff }.map(\.element)
        return Array(list.suffix(maxStates))
    }

    /// Newest change first: for each pair of neighbouring states, what differs and when it must have happened (after `after`, seen by `before`).
    struct Step: Identifiable, Equatable { let after: Date; let before: Date; let changes: [ConfigChange]; var id: Date { before } }
    static func timeline(_ states: [ConfigState]) -> [Step] {
        guard states.count >= 2 else { return [] }
        return (1 ..< states.count).reversed().map { i in
            Step(after: states[i - 1].lastSeen, before: states[i].since, changes: compare(old: states[i - 1].values, new: states[i].values))
        }
    }
}

@MainActor
final class ConfigHistoryStore: ObservableObject {
    static let shared = ConfigHistoryStore()
    @Published private(set) var data: [String: [ConfigState]] = [:]
    private let url: URL?
    private let writer = DispatchQueue(label: "confighistory.writer", qos: .utility)

    init(url: URL? = ConfigHistoryStore.defaultURL()) {
        self.url = url
        if let url, let raw = try? Data(contentsOf: url), let d = try? JSONDecoder().decode([String: [ConfigState]].self, from: raw) { data = d }
    }

    nonisolated static func defaultURL() -> URL? {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?.appendingPathComponent("config-history.json")
    }

    func states(_ id: UUID) -> [ConfigState] { data[id.uuidString] ?? [] }

    /// Remembers what this look saw. Returns false when the list was too short or empty to be believed.
    @discardableResult
    func record(_ list: [PGSetting], for id: UUID, now: Date = Date()) -> Bool {
        guard let values = ConfigHistoryRules.values(list) else { return false }
        data[id.uuidString] = ConfigHistoryRules.recording(values, into: states(id), now: now)
        persist()
        return true
    }

    func remove(_ id: UUID) { if data.removeValue(forKey: id.uuidString) != nil { persist() } }
    func flush() { writer.sync {} }

    private func persist() {
        guard let url, let raw = try? JSONEncoder().encode(data) else { return }
        writer.async {
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}
