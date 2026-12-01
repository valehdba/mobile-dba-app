import Foundation
import NIOCore
import PostgresNIO

/// PostgreSQL's server log, read through SQL: `pg_ls_logdir()` lists the files (needs pg_monitor) and `pg_read_binary_file()` reads a byte range
/// (needs pg_read_server_files, or superuser). File names are only ever taken from `pg_ls_logdir()`, never built from user input, so a path
/// cannot be steered outside the log directory.
extension PostgresDirect {
    static let logListGrantHint = "This PostgreSQL user cannot list the log files. Grant it: GRANT pg_monitor TO <user>;"
    static let logReadGrantHint = "This PostgreSQL user cannot read the log files. Grant it: GRANT pg_read_server_files TO <user>; (or use a superuser)."
    private static let readCap = 256 * 1024          // most one follow poll reads
    private static let tailStart = 64 * 1024         // first guess for how many bytes N lines need
    private static let tailMax = 4 * 1024 * 1024
    private static let searchChunk = 1024 * 1024
    static let searchMaxBytes = 32 * 1024 * 1024

    private static func privilege(_ error: Error, hint: String) -> Error {
        (error as? PSQLError)?.serverInfo?[.sqlState] == "42501" ? BackendError.invalid(hint) : error
    }

    static func logFiles(_ db: DirectDatabase, password: String) async throws -> [LogFile] {
        try await withConnection(db, password: password) { conn in try await listLogFiles(conn) }
    }

    private static func listLogFiles(_ conn: PostgresConnection) async throws -> [LogFile] {
        let collector = try await rows(conn, "SELECT current_setting('logging_collector') AS c").first?["c"].decode(String.self) ?? "off"
        let files: [PostgresRandomAccessRow]
        do {
            files = try await rows(conn, "SELECT name, size, modification FROM pg_ls_logdir() ORDER BY modification DESC, name DESC LIMIT 60")
        } catch { throw privilege(error, hint: logListGrantHint) }
        if files.isEmpty {
            throw BackendError.invalid(collector == "on"
                ? "The log directory has no files yet."
                : "logging_collector is off, so PostgreSQL writes its log to stderr and there are no log files to read. Turn it on in postgresql.conf (restart needed).")
        }
        return try files.map { r in
            let name = try r["name"].decode(String.self)
            return LogFile(id: name, title: name, size: try r["size"].decode(Int64.self), modified: try r["modification"].decode(Date.self))
        }
    }

    /// One byte range of one listed file, with the file's current size.
    private static func readRange(_ conn: PostgresConnection, file: String, offset: Int64, length: Int) async throws -> (data: Data, size: Int64) {
        let q: PostgresQuery = """
        SELECT pg_read_binary_file(current_setting('log_directory') || '/' || l.name, \(offset), \(Int64(length))) AS data, l.size AS size
          FROM pg_ls_logdir() l WHERE l.name = \(file)
        """
        var result: (Data, Int64)?
        do {
            for try await row in try await conn.query(q, logger: logger) {
                let r = row.makeRandomAccess()
                let bytes = try r["data"].decode(ByteBuffer.self)
                result = (Data(bytes.readableBytesView), try r["size"].decode(Int64.self))
            }
        } catch { throw privilege(error, hint: logReadGrantHint) }
        guard let result else { throw BackendError.invalid("That log file is gone (PostgreSQL rotated it away). Pick the newest file.") }
        return result
    }

    private static func fileSize(_ conn: PostgresConnection, file: String) async throws -> Int64 {
        let q: PostgresQuery = "SELECT size FROM pg_ls_logdir() WHERE name = \(file)"
        for try await row in try await conn.query(q, logger: logger) { return try row.makeRandomAccess()["size"].decode(Int64.self) }
        throw BackendError.invalid("That log file is gone (PostgreSQL rotated it away). Pick the newest file.")
    }

    private static func newerFile(_ conn: PostgresConnection, than file: String) async -> String? {
        guard let files = try? await listLogFiles(conn), let current = files.first(where: { $0.id == file }), let newest = files.first else { return nil }
        return newest.id != file && (newest.modified ?? .distantPast) > (current.modified ?? .distantPast) ? newest.id : nil
    }

    // MARK: tail

    /// The last `lines` entries of a file. Reads backwards in growing steps until there are enough lines or the file starts.
    static func logTail(_ db: DirectDatabase, password: String, file: String, lines: Int) async throws -> LogChunk {
        guard (1 ... 5000).contains(lines) else { throw BackendError.invalid("lines must be between 1 and 5000") }
        return try await withConnection(db, password: password) { conn in try await tail(conn, file: file, lines: lines) }
    }

    private static func tail(_ conn: PostgresConnection, file: String, lines: Int) async throws -> LogChunk {
        let size = try await fileSize(conn, file: file)
        var take = Int64(tailStart)
        while true {
            take = min(take, size)
            let (data, _) = try await readRange(conn, file: file, offset: size - take, length: Int(take))
            let entries = LogParser.entries(from: LogParser.complete(data, final: true).text, dropFirstPartial: take < size)
            if entries.count >= lines || take >= size || take >= Int64(tailMax) {
                return LogChunk(entries: Array(entries.suffix(lines)), cursor: .offset(size), newerFile: await newerFile(conn, than: file))
            }
            take *= 4
        }
    }

    // MARK: follow

    /// What was appended after `offset`. A file that got shorter was truncated or replaced: that is a reset (a fresh tail).
    static func logFollow(_ db: DirectDatabase, password: String, file: String, offset: Int64, tailLines: Int) async throws -> LogChunk {
        try await withConnection(db, password: password) { conn in
            let size = try await fileSize(conn, file: file)
            if size < offset {
                var fresh = try await tail(conn, file: file, lines: tailLines)
                fresh.reset = true
                return fresh
            }
            let newer = await newerFile(conn, than: file)
            if size == offset { return LogChunk(entries: [], cursor: .offset(offset), newerFile: newer) }
            var start = offset, skipped: Int64 = 0
            if size - offset > Int64(readCap) {      // a burst: keep the newest part, say how much was skipped
                start = size - Int64(readCap)
                skipped = start - offset
            }
            let (data, _) = try await readRange(conn, file: file, offset: start, length: Int(size - start))
            var (text, consumed) = LogParser.complete(data, final: false)
            if consumed == 0, data.count >= readCap { (text, consumed) = LogParser.complete(data, final: true) }   // one enormous line: take it as it is
            return LogChunk(entries: LogParser.entries(from: text, dropFirstPartial: skipped > 0), cursor: .offset(start + Int64(consumed)),
                            skippedBytes: skipped, newerFile: newer)
        }
    }

    // MARK: search

    /// Matches in the whole file, newest first, reading backwards in 1 MiB steps (up to 32 MiB) and stopping at `limit` matches.
    static func logSearch(_ db: DirectDatabase, password: String, file: String, query: String, limit: Int) async throws -> LogSearchResult {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, q.count <= 200, (1 ... 1000).contains(limit) else { throw BackendError.invalid("Type 1 to 200 characters to search for.") }
        return try await withConnection(db, password: password) { conn in
            let size = try await fileSize(conn, file: file)
            var pos = size, scanned: Int64 = 0
            var carry = Data()
            var matches: [LogEntry] = []
            var limitHit = false
            while pos > 0, scanned < Int64(searchMaxBytes), !limitHit {
                let take = min(pos, Int64(searchChunk))
                let start = pos - take
                var data = try await readRange(conn, file: file, offset: start, length: Int(take)).data
                data.append(carry)
                var body = data
                carry = Data()
                if start > 0, let firstNewline = data.firstIndex(of: 0x0A) {   // the first line may continue in the older chunk: hold it back
                    let cut = firstNewline - data.startIndex + 1
                    carry = Data(data.prefix(cut))
                    body = Data(data.dropFirst(cut))
                } else if start > 0 {
                    carry = data
                    body = Data()
                }
                let found = LogParser.entries(from: LogParser.complete(body, final: true).text, dropFirstPartial: false).filter { LogFilter.matches($0, q) }
                for e in found.reversed() {
                    matches.append(e)
                    if matches.count >= limit { limitHit = true; break }
                }
                pos = start
                scanned += take
            }
            if pos == 0, !carry.isEmpty, !limitHit {   // nothing older is left to complete it
                for e in LogParser.entries(from: LogParser.complete(carry, final: true).text, dropFirstPartial: false).filter({ LogFilter.matches($0, q) }).reversed() { matches.append(e) }
            }
            return LogSearchResult(matches: Array(matches.prefix(limit)), scannedBytes: scanned, reachedStart: pos == 0, limitHit: limitHit)
        }
    }
}
