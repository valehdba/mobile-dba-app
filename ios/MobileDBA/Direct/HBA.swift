import Foundation
import PostgresNIO

// F35: the server's access rules (`pg_hba.conf`, read through the `pg_hba_file_rules` view) in order, with what is wrong with them, and a way to ask
// "which rule would decide this connection?". Read-only: nothing here changes a rule.
//
// PostgreSQL uses the FIRST rule that matches and never goes on to the next, whatever the outcome. So a rule that is covered by an earlier one can never
// be used (a mistake that looks fine in the file), and a broad `trust` or `reject` early on decides more than it seems to.
//
// The asking is exact for what it can decide (type, database, user name, address, SSL or not) and says "cannot tell" for what needs the server (a group
// membership `+role`, a file include `@file`, `samerole`, a host name, `samehost`/`samenet`): it stops at the first rule it cannot settle and says so,
// instead of guessing past it.

struct HBARule: Identifiable, Equatable, Sendable {
    let line: Int
    let type: String?            // local, host, hostssl, hostnossl, hostgssenc, hostnogssenc; nil on a line that is not valid
    let databases: [String]
    let users: [String]
    let address: String?
    let netmask: String?
    let method: String?
    let options: [String]
    let error: String?
    var id: Int { line }

    var isValid: Bool { error == nil && type != nil }
    var isLocal: Bool { type == "local" }

    /// `10.0.0.0/8`, `all`, `samehost`, a host name, or nil for a local rule.
    var addressText: String? {
        guard let a = address, !a.isEmpty else { return nil }
        if let m = netmask, !m.isEmpty, let bits = HBA.prefixLength(netmask: m) { return "\(a)/\(bits)" }
        return a
    }
}

struct HBAFinding: Equatable, Identifiable {
    let line: Int
    let severity: Severity
    let text: String
    var id: String { "\(line)-\(text)" }
}

struct ConnectionProbe: Equatable {
    enum Kind: String, CaseIterable, Identifiable { case local = "Local socket", host = "TCP, no SSL", hostssl = "TCP with SSL"
        var id: String { rawValue } }
    var kind: Kind = .host
    var database = ""
    var user = ""
    var address = ""                 // the client's IP address (host kinds)
    var replication = false          // a replication connection (database "replication" in a rule)
}

enum HBAResult: Equatable {
    case matched(HBARule)
    case cannotTell(HBARule, why: String)       // this rule might apply, and it depends on something that is not known here
    case noRule                                 // PostgreSQL refuses: "no pg_hba.conf entry"
}

enum HBA {
    // MARK: addresses

    static func ipv4(_ s: String) -> UInt32? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 4 else { return nil }
        var v: UInt32 = 0
        for part in p { guard let n = UInt32(part), n <= 255, !part.isEmpty, part.allSatisfy(\.isNumber) else { return nil }; v = v << 8 | n }
        return v
    }

    /// An IPv6 address as 16 bytes (no zone ids, no embedded IPv4), or nil.
    static func ipv6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard s.contains(":"), inet_pton(AF_INET6, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    static func prefixLength(netmask: String) -> Int? {
        if let m = ipv4(netmask) {
            let bits = m.nonzeroBitCount
            return m == (bits == 0 ? 0 : UInt32.max << UInt32(32 - bits)) ? bits : nil
        }
        if let b = ipv6(netmask) {
            var bits = 0; var seenZero = false
            for byte in b { for i in (0 ..< 8).reversed() { let one = (byte >> UInt8(i)) & 1 == 1; if one { if seenZero { return nil }; bits += 1 } else { seenZero = true } } }
            return bits
        }
        return nil
    }

    /// Is `ip` inside `network/bits`? nil when either is not an address of the same family.
    static func contains(network: String, bits: Int, ip: String) -> Bool? {
        if let n = ipv4(network), let x = ipv4(ip) {
            guard (0 ... 32).contains(bits) else { return nil }
            let mask: UInt32 = bits == 0 ? 0 : UInt32.max << UInt32(32 - bits)
            return n & mask == x & mask
        }
        if let n = ipv6(network), let x = ipv6(ip) {
            guard (0 ... 128).contains(bits) else { return nil }
            for i in 0 ..< 16 {
                let take = max(0, min(8, bits - i * 8))
                let mask: UInt8 = take == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - take))
                if n[i] & mask != x[i] & mask { return false }
            }
            return true
        }
        return nil
    }

    static func isLoopback(_ ip: String) -> Bool {
        if let v = ipv4(ip) { return v >> 24 == 127 }
        if let v = ipv6(ip) { return v == [UInt8](repeating: 0, count: 15) + [1] }
        return false
    }

    /// The network of a rule as (address, prefix bits), when it is one.
    private static func network(_ r: HBARule) -> (String, Int)? {
        guard let a = r.address, !a.isEmpty else { return nil }
        if let m = r.netmask, let bits = prefixLength(netmask: m), ipv4(a) != nil || ipv6(a) != nil { return (a, bits) }
        if a.contains("/") {
            let p = a.split(separator: "/")
            if p.count == 2, let bits = Int(p[1]) { return (String(p[0]), bits) }
        }
        if ipv4(a) != nil { return (a, 32) }
        if ipv6(a) != nil { return (a, 128) }
        return nil
    }

    // MARK: matching a connection

    private enum Tri { case yes, no, unknown(String) }

    private static func typeMatches(_ r: HBARule, _ p: ConnectionProbe) -> Tri {
        switch (r.type ?? "", p.kind) {
        case ("local", .local): return .yes
        case ("local", _), (_, .local): return .no
        case ("host", _): return .yes
        case ("hostssl", .hostssl): return .yes
        case ("hostssl", _): return .no
        case ("hostnossl", .host): return .yes
        case ("hostnossl", _): return .no
        default: return .unknown("it depends on GSSAPI encryption, which cannot be checked here")
        }
    }

    private static func databaseMatches(_ r: HBARule, _ p: ConnectionProbe) -> Tri {
        var unknown: String?
        for d in r.databases {
            if p.replication { if d == "replication" { return .yes }; continue }
            if d == "replication" { continue }
            if d == "all" { return .yes }
            if d == "sameuser" { if p.database == p.user { return .yes } else { continue } }
            if d == "samerole" || d.hasPrefix("+") || d.hasPrefix("@") { unknown = "it names \(d), which depends on the server's roles or a file"; continue }
            if d == p.database { return .yes }
        }
        return unknown.map { .unknown($0) } ?? .no
    }

    private static func userMatches(_ r: HBARule, _ p: ConnectionProbe) -> Tri {
        var unknown: String?
        for u in r.users {
            if u == "all" || u == p.user { return .yes }
            if u.hasPrefix("+") || u.hasPrefix("@") { unknown = "it names \(u), which depends on a group membership or a file"; continue }
        }
        return unknown.map { .unknown($0) } ?? .no
    }

    private static func addressMatches(_ r: HBARule, _ p: ConnectionProbe) -> Tri {
        if r.isLocal { return .yes }
        guard let a = r.address, !a.isEmpty else { return .yes }
        if a == "all" { return .yes }
        if a == "samehost" || a == "samenet" { return .unknown("it names \(a), which depends on the server's own addresses") }
        if let (net, bits) = network(r) {
            guard !p.address.isEmpty else { return .unknown("no client address was given") }
            guard let inside = contains(network: net, bits: bits, ip: p.address) else { return p.address.isEmpty ? .unknown("no client address was given") : .no }
            return inside ? .yes : .no
        }
        return .unknown("it names a host (\(a)), which needs a name lookup")
    }

    static func match(_ rules: [HBARule], _ probe: ConnectionProbe) -> HBAResult {
        for r in rules.sorted(by: { $0.line < $1.line }) where r.isValid {
            var why: String?
            var failed = false
            for t in [typeMatches(r, probe), databaseMatches(r, probe), userMatches(r, probe), addressMatches(r, probe)] {
                switch t {
                case .yes: continue
                case .no: failed = true
                case let .unknown(w): if why == nil { why = w }
                }
                if failed { break }
            }
            if failed { continue }
            if let why { return .cannotTell(r, why: why) }
            return .matched(r)
        }
        return .noRule
    }

    /// What the result means, in a sentence.
    static func sentence(_ result: HBAResult) -> String {
        switch result {
        case .noRule: return "No rule matches: PostgreSQL refuses this connection (\"no pg_hba.conf entry\")."
        case let .cannotTell(r, why): return "Line \(r.line) might decide this, but \(why). The rules after it were not looked at."
        case let .matched(r):
            switch r.method ?? "" {
            case "reject": return "Line \(r.line) decides it: the connection is rejected."
            case "trust": return "Line \(r.line) decides it: allowed without a password."
            case "peer", "ident": return "Line \(r.line) decides it: allowed if the operating-system user matches (\(r.method ?? ""))."
            default: return "Line \(r.line) decides it: the client must authenticate with \(r.method ?? "?")."
            }
        }
    }

    // MARK: rules that can never be used

    /// Does `a` cover every connection `b` would match? Only says yes when it is certain.
    static func covers(_ a: HBARule, _ b: HBARule) -> Bool {
        guard a.isValid, b.isValid else { return false }
        // type
        let typeOK: Bool
        switch (a.type ?? "", b.type ?? "") {
        case let (x, y) where x == y: typeOK = true
        case ("host", "hostssl"), ("host", "hostnossl"): typeOK = true
        default: typeOK = false
        }
        guard typeOK else { return false }
        // database: "all" does not cover "replication"
        let dbOK = a.databases.contains("all") ? !b.databases.contains("replication") : Set(b.databases).isSubset(of: Set(a.databases))
        guard dbOK else { return false }
        // user
        guard a.users.contains("all") || Set(b.users).isSubset(of: Set(a.users)) else { return false }
        // address
        if a.isLocal { return true }
        if a.address == "all" { return true }
        if let (an, ab) = network(a), let (bn, bb) = network(b) { return ab <= bb && contains(network: an, bits: ab, ip: bn) == true }
        if let x = a.address, let y = b.address, !x.isEmpty, x == y, network(a) == nil { return true }       // the same keyword or host name
        return false
    }

    // MARK: findings

    static func findings(_ rules: [HBARule]) -> [HBAFinding] {
        var out: [HBAFinding] = []
        let sorted = rules.sorted { $0.line < $1.line }
        for r in sorted where !r.isValid {
            out.append(HBAFinding(line: r.line, severity: .critical, text: "Line \(r.line) is ignored by the server: \(r.error ?? "unknown error")."))
        }
        for (i, r) in sorted.enumerated() where r.isValid {
            if let earlier = sorted[..<i].first(where: { covers($0, r) }) {
                out.append(HBAFinding(line: r.line, severity: .warning, text: "Line \(r.line) can never be used: line \(earlier.line) already decides every connection it would match."))
                continue
            }
            let loop = r.isLocal || (network(r).map { isLoopback($0.0) } ?? false)
            switch r.method ?? "" {
            case "trust":
                if !loop { out.append(HBAFinding(line: r.line, severity: .critical, text: "Line \(r.line): anyone who can reach the server from \(r.addressText ?? "anywhere") connects as \(describe(r.users)) without a password.")) }
                else if r.isLocal, r.users.contains("all") { out.append(HBAFinding(line: r.line, severity: .warning, text: "Line \(r.line): any user on the server's own machine can connect as any database user without a password (local trust).")) }
            case "password": out.append(HBAFinding(line: r.line, severity: .critical, text: "Line \(r.line): method password sends the password in clear text. Use scram-sha-256 (with hostssl)."))
            case "md5": out.append(HBAFinding(line: r.line, severity: .warning, text: "Line \(r.line): method md5 is deprecated. Use scram-sha-256."))
            default: break
            }
            if r.type == "host", !loop, r.method != "reject" { out.append(HBAFinding(line: r.line, severity: .warning, text: "Line \(r.line): host allows connections without SSL from \(r.addressText ?? "anywhere"). Use hostssl so the traffic is encrypted.")) }
            if let net = network(r), net.1 == 0, r.method != "reject" { out.append(HBAFinding(line: r.line, severity: .warning, text: "Line \(r.line): open to every address (\(r.addressText ?? "")). Narrow it to the networks that need it.")) }
        }
        return out.sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.line < $1.line }
    }

    private static func describe(_ users: [String]) -> String { users.contains("all") ? "any user" : users.joined(separator: ", ") }
}

extension PostgresDirect {
    static let hbaSQL = """
    SELECT line_number::int AS line, type::text AS type, database::text[] AS dbs, user_name::text[] AS users, address::text AS address, netmask::text AS netmask,
           auth_method::text AS method, options::text[] AS options, error::text AS error
      FROM pg_hba_file_rules ORDER BY line_number
    """

    static func hbaRules(_ db: DirectDatabase, password: String) async throws -> [HBARule] {
        try await withConnection(db, password: password) { conn in
            do {
                return try await rows(conn, hbaSQL).compactMap { r in
                    guard let line = try? r["line"].decode(Int.self) else { return nil }
                    func s(_ k: String) -> String? { ((try? r[k].decode(String?.self)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
                    return HBARule(line: line, type: s("type"), databases: (try? r["dbs"].decode([String]?.self)) ?? nil ?? [], users: (try? r["users"].decode([String]?.self)) ?? nil ?? [],
                                   address: s("address"), netmask: s("netmask"), method: s("method"), options: (try? r["options"].decode([String]?.self)) ?? nil ?? [], error: s("error"))
                }
            } catch {
                if (error as? PSQLError)?.serverInfo?[.sqlState] == "42501" {
                    throw BackendError.privilege("pg_hba_file_rules can be read only by a superuser. A superuser can allow another user with: GRANT EXECUTE ON FUNCTION pg_hba_file_rules() TO <user>; GRANT SELECT ON pg_hba_file_rules TO <user>;")
                }
                throw error
            }
        }
    }
}
