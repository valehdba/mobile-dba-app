import Foundation

// F48: saved commands for the SSH terminal. Only a name and one line of text, kept in one file in the app's folder (excluded from backups), at most 50.
// A command is put in the terminal WITHOUT the Enter key, so it can be read (and edited) on screen first; running it straight away is a separate, confirmed
// action that shows the exact line. A command is a single line with no control characters, so nothing can hide an Enter, an escape sequence or a second
// command on another line.

struct SSHCommand: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var text: String
}

enum SSHCommandRules {
    static let maxCommands = 50
    static let maxNameLength = 60
    static let maxTextLength = 500

    /// Why this text cannot be a saved command, or nil.
    static func textProblem(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "There is no command to save." }
        if t.count > maxTextLength { return "The command is too long (at most \(maxTextLength) characters)." }
        if t.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\t") || $0.value == 0x7F || ($0.value >= 0x80 && $0.value < 0xA0) || $0 == "\u{2028}" || $0 == "\u{2029}" }) {
            return "A command must be one line with no control characters."
        }
        return nil
    }

    /// Adds or replaces (same name, ignoring case); the newest first. Returns the reason when it cannot be saved.
    static func saving(name rawName: String, text rawText: String, into list: [SSHCommand]) -> (list: [SSHCommand], problem: String?) {
        let name = String(rawName.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(maxNameLength))
        if name.isEmpty { return (list, "Give the command a name.") }
        if let p = textProblem(rawText) { return (list, p) }
        let text = rawText.trimmingCharacters(in: .whitespaces)
        var out = list.filter { $0.name.compare(name, options: .caseInsensitive) != .orderedSame }
        out.insert(SSHCommand(name: name, text: text), at: 0)
        if out.count > maxCommands { return (list, "At most \(maxCommands) commands. Delete one first.") }
        return (out, nil)
    }

    /// What is typed into the terminal: the text alone (to be read, then Enter), or with the Enter key.
    static func keystrokes(_ c: SSHCommand, run: Bool) -> String { run ? c.text + "\r" : c.text }

    /// Read-only commands worth having on a database server, offered to add with one tap.
    static let starters: [(name: String, text: String)] = [
        ("Disk space", "df -h"),
        ("Memory", "free -h"),
        ("Load and uptime", "uptime"),
        ("Biggest processes", "ps aux --sort=-%mem | head -15"),
        ("PostgreSQL service log", "journalctl -u postgresql --no-pager -n 100"),
        ("PostgreSQL clusters (Debian)", "pg_lsclusters"),
        ("Disk activity", "iostat -x 1 3"),
        ("Biggest files in the data directory", "du -sh /var/lib/postgresql/* 2>/dev/null"),
    ]
}

@MainActor
final class SSHCommands: ObservableObject {
    static let shared = SSHCommands()
    @Published private(set) var items: [SSHCommand] = []
    private let url: URL?
    private let writer = DispatchQueue(label: "sshcommands.writer", qos: .utility)

    init(url: URL? = SSHCommands.defaultURL()) {
        self.url = url
        if let url, let raw = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([SSHCommand].self, from: raw) {
            items = list.filter { SSHCommandRules.textProblem($0.text) == nil }          // a hand-edited file can never smuggle a control character in
        }
    }

    nonisolated static func defaultURL() -> URL? {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appendingPathComponent("ssh-commands.json")
    }

    /// Returns the reason it could not be saved, or nil.
    func save(name: String, text: String) -> String? {
        let r = SSHCommandRules.saving(name: name, text: text, into: items)
        if r.problem == nil { items = r.list; persist() }
        return r.problem
    }

    func delete(_ id: UUID) { items.removeAll { $0.id == id }; persist() }

    /// Waits until everything saved so far is in the file (tests).
    func flush() { writer.sync {} }

    private func persist() {
        guard let url, let raw = try? JSONEncoder().encode(items) else { return }
        writer.async {
            try? raw.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var u = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}
