import Foundation

// A database log you can read from the phone: PostgreSQL's server log files and Oracle's alert log. This file is the pure part
// (parsing, severity, search, the on-screen buffer); the readers are in PostgresLog.swift and OracleLog.swift, the screen in Views/LogViewerView.swift.

struct LogFile: Identifiable, Hashable, Sendable {
    let id: String               // PostgreSQL: the file name. Oracle: "alert"
    let title: String
    let size: Int64?
    let modified: Date?
}

struct LogEntry: Identifiable, Hashable, Sendable {
    let id = UUID()
    let time: Date?              // Oracle gives it separately; PostgreSQL has it inside the text (log_line_prefix)
    let text: String
    let severity: Severity

    init(time: Date? = nil, text: String) {
        self.time = time
        self.text = text
        self.severity = LogSeverity.classify(text)
    }
}

/// Where to continue from: a byte offset in a PostgreSQL file, or the last `record_id` seen in Oracle's alert log.
enum LogCursor: Hashable, Sendable {
    case offset(Int64)
    case record(Int64)
}

struct LogChunk: Sendable {
    var entries: [LogEntry]
    var cursor: LogCursor
    var reset = false             // the file was truncated or replaced: what was on screen is stale
    var skippedBytes: Int64 = 0   // more arrived since the last poll than one read returns: the oldest part was skipped
    var newerFile: String?        // PostgreSQL rotated to a new file while this one was open
}

struct LogSearchResult: Sendable {
    var matches: [LogEntry]       // newest first
    var scannedBytes: Int64?      // PostgreSQL: how far back the search went
    var reachedStart: Bool        // the whole log was searched
    var limitHit: Bool            // stopped because there were more matches than the limit
}

enum LogSeverity {
    /// PANIC / FATAL and the Oracle errors that mean trouble are critical; other errors and warnings are warnings.
    static func classify(_ text: String) -> Severity {
        let t = text.uppercased()
        if t.contains(" PANIC:") || t.contains(" FATAL:") || t.hasPrefix("PANIC:") || t.hasPrefix("FATAL:") { return .critical }
        if t.contains("OUT OF MEMORY") || t.contains("DATABASE SYSTEM IS SHUT DOWN") || t.contains("DATABASE SYSTEM WAS INTERRUPTED") { return .critical }
        for code in ["ORA-00600", "ORA-07445", "ORA-04031", "ORA-19809", "ORA-01578", "ORA-00257", "ORA-16038"] where t.contains(code) { return .critical }
        if t.contains(" ERROR:") || t.hasPrefix("ERROR:") || t.contains(" WARNING:") || t.hasPrefix("WARNING:") { return .warning }
        if t.contains("ORA-") || t.contains("TNS-") || t.contains("DEADLOCK DETECTED") { return .warning }
        return .ok
    }
}

enum LogParser {
    /// Splits freshly read bytes into the text that is complete and how many bytes that used. When `final` is false a last line without its
    /// newline is held back (consumed stops before it) so the next read, which starts there, gets it whole.
    static func complete(_ data: Data, final: Bool) -> (text: String, consumed: Int) {
        guard !data.isEmpty else { return ("", 0) }
        var end = data.count
        if !final {
            guard let lastNewline = data.lastIndex(of: 0x0A) else { return ("", 0) }
            end = lastNewline - data.startIndex + 1
        }
        return (String(decoding: data.prefix(end), as: UTF8.self), end)
    }

    /// Lines to entries. A line that starts with whitespace continues the previous one (multi-line statements). When the bytes began in the
    /// middle of a file, the first line is a fragment and is dropped.
    static func entries(from text: String, dropFirstPartial: Bool) -> [LogEntry] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        if dropFirstPartial, !lines.isEmpty { lines.removeFirst() }
        var out: [String] = []
        for line in lines {
            let continues = line.first == " " || line.first == "\t"
            if continues, !out.isEmpty { out[out.count - 1] += "\n" + line } else { out.append(line) }
        }
        return out.filter { !$0.isEmpty }.map { LogEntry(text: $0) }
    }
}

enum LogFilter {
    /// Case-insensitive; an empty query matches everything. `problemsOnly` keeps warnings and errors.
    static func apply(_ entries: [LogEntry], query: String, problemsOnly: Bool) -> [LogEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return entries.filter { e in
            (!problemsOnly || e.severity != .ok) && (q.isEmpty || e.text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    static func matches(_ entry: LogEntry, _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || entry.text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// The text with every match of `query` marked, for the screen.
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var out = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return out }
        var from = text.startIndex
        while from < text.endIndex, let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: from ..< text.endIndex) {
            if let lo = AttributedString.Index(r.lowerBound, within: out), let hi = AttributedString.Index(r.upperBound, within: out) {
                out[lo ..< hi].backgroundColor = .yellow.opacity(0.35)
                out[lo ..< hi].inlinePresentationIntent = .stronglyEmphasized
            }
            from = r.upperBound
        }
        return out
    }
}

/// What is on screen: the newest entries, capped so a busy log does not grow without bound.
struct LogBuffer: Sendable {
    static let cap = 5000
    private(set) var entries: [LogEntry] = []
    private(set) var cursor: LogCursor?
    private(set) var skippedBytes: Int64 = 0

    mutating func replace(with chunk: LogChunk) {
        entries = Array(chunk.entries.suffix(Self.cap))
        cursor = chunk.cursor
        skippedBytes = chunk.skippedBytes
    }

    /// A follow poll: appended, or a replacement when the file was rotated or truncated.
    mutating func apply(_ chunk: LogChunk) {
        if chunk.reset { replace(with: chunk); return }
        entries.append(contentsOf: chunk.entries)
        if entries.count > Self.cap { entries.removeFirst(entries.count - Self.cap) }
        cursor = chunk.cursor
        skippedBytes += chunk.skippedBytes
    }

    mutating func clear() { entries = []; cursor = nil; skippedBytes = 0 }
}
