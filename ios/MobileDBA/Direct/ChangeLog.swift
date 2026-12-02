import Foundation

// F32: a record, on this phone, of every change the app made to a database: ending or cancelling a session, a change to users and permissions, a
// storage change. When, which database, the exact SQL that ran, and whether it worked.
//
// It is written by the BACKEND, in the one place every such change passes through, so no screen can forget it, and it only records changes that
// reached the server: a dry run changes nothing and is not recorded, and a change refused before it was sent (a switch that is off, a session that was
// already gone) is not an attempt on the database. What it keeps is deliberately small: the SQL as it was SHOWN to the user (a password is
// "********", never the SCRAM verifier and never the clear text), session numbers and user names, and a short result. Never the text of a query.
// Stored in one file in the app's own folder, not in backups, never sent anywhere (the user may share it from the log screen).

struct ChangeEntry: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case session, users, storage, maintenance
        var label: String { switch self { case .session: return "Sessions"; case .users: return "Users and permissions"; case .storage: return "Storage"; case .maintenance: return "Maintenance" } }
        var symbol: String { switch self { case .session: return "bolt.slash"; case .users: return "person.2.badge.gearshape"; case .storage: return "internaldrive"; case .maintenance: return "wrench.and.screwdriver" } }
    }
    enum Outcome: String, Codable, Sendable { case done, failed }

    var id = UUID()
    var time: Date
    var databaseID: UUID
    var databaseName: String
    var kind: Kind
    var title: String
    var sql: [String]
    var outcome: Outcome
    var detail: String?

    /// One entry as plain text, for sharing.
    var text: String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = .current
        var lines = ["\(f.string(from: time))  \(databaseName)  \(outcome == .done ? "DONE" : "FAILED")  \(title)"]
        lines += sql.map { "    \($0)" }
        if let detail, !detail.isEmpty { lines.append("    -> \(detail)") }
        return lines.joined(separator: "\n")
    }
}

enum ChangeLogRules {
    static let maxEntries = 1_000
    static let maxAge: TimeInterval = 365 * 24 * 3600
    static let maxDetail = 400
    static let maxSQL = 20                        // statements kept per entry
    static let maxSQLLength = 600

    /// Newest last. Older than a year, and beyond the cap, are forgotten.
    static func appending(_ e: ChangeEntry, to list: [ChangeEntry], now: Date = Date()) -> [ChangeEntry] {
        var out = list + [e]
        out.sort { $0.time < $1.time }
        out.removeAll { $0.time < now.addingTimeInterval(-maxAge) }
        if out.count > maxEntries { out.removeFirst(out.count - maxEntries) }
        return out
    }

    /// Keeps an entry small and single-purpose: a long error text or statement list is cut, never stored whole.
    static func tidy(_ e: ChangeEntry) -> ChangeEntry {
        var t = e
        t.title = String(e.title.prefix(200))
        t.databaseName = String(e.databaseName.prefix(100))
        t.sql = e.sql.prefix(maxSQL).map { String($0.prefix(maxSQLLength)) }
        t.detail = e.detail.map { String($0.prefix(maxDetail)) }
        return t
    }
}

/// The store. Can be written from any thread (the backend is not on the main actor) and read by screens.
final class ChangeLogStore: ObservableObject, @unchecked Sendable {
    static let shared = ChangeLogStore()
    @Published private(set) var revision = 0

    private let lock = NSLock()
    private var list: [ChangeEntry] = []
    private let url: URL?
    private let writer = DispatchQueue(label: "changelog.writer", qos: .utility)     // one at a time: two saves must not finish out of order

    init(url: URL? = ChangeLogStore.defaultURL()) {
        self.url = url
        if let url, let raw = try? Data(contentsOf: url) {
            let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
            list = (try? d.decode([ChangeEntry].self, from: raw)) ?? []              // a damaged file is a fresh start, never a crash
        }
    }

    static func defaultURL() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("changelog.json")
    }

    var entries: [ChangeEntry] { lock.lock(); defer { lock.unlock() }; return list }          // oldest first
    var count: Int { entries.count }

    func record(_ entry: ChangeEntry) {
        lock.lock()
        list = ChangeLogRules.appending(ChangeLogRules.tidy(entry), to: list)
        lock.unlock()
        save()
        DispatchQueue.main.async { self.revision += 1 }
    }

    func clear() {
        lock.lock(); list = []; lock.unlock()
        save()
        DispatchQueue.main.async { self.revision += 1 }
    }

    var fileBytes: Int {
        guard let url, let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? Int) ?? 0
    }

    /// The state is read when the write runs, not when it was asked for: two threads asking at once can never leave an older state in the file.
    private func save() {
        guard let url else { return }
        writer.async {
            let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
            guard let raw = try? e.encode(self.entries) else { return }
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}

enum ChangeLogFilter {
    /// Newest first, optionally for one database and one kind.
    static func apply(_ entries: [ChangeEntry], database: UUID?, kind: ChangeEntry.Kind?) -> [ChangeEntry] {
        entries.filter { (database == nil || $0.databaseID == database) && (kind == nil || $0.kind == kind) }.sorted { $0.time > $1.time }
    }

    static func text(_ entries: [ChangeEntry]) -> String { entries.map(\.text).joined(separator: "\n\n") }
}

// MARK: - Where it is written: the backend

extension DirectBackend {
    /// Runs one change and records it, whatever the result. Only called for changes that are really sent to the server.
    func recorded<T: Sendable>(_ kind: ChangeEntry.Kind, title: String, sql: [String], store: ChangeLogStore = .shared,
                               detail: @Sendable (T) -> String? = { _ in nil }, _ op: () async throws -> T) async throws -> T {
        do {
            let result = try await op()
            store.record(ChangeEntry(time: Date(), databaseID: db.id, databaseName: db.name.isEmpty ? db.host : db.name, kind: kind, title: title, sql: sql,
                                     outcome: .done, detail: detail(result)))
            return result
        } catch {
            store.record(ChangeEntry(time: Date(), databaseID: db.id, databaseName: db.name.isEmpty ? db.host : db.name, kind: kind, title: title, sql: sql,
                                     outcome: .failed, detail: DirectErrors.describe(error)))
            throw error
        }
    }
}
