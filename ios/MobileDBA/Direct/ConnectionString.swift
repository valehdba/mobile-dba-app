import Foundation

// F71: fill the add-database form from a connection string, the way it is written everywhere else: a PostgreSQL URL (`postgresql://user:pass@host:5432/db?sslmode=require`),
// libpq's `host=... port=... dbname=... user=... password=...`, an Oracle EZConnect (`user/pass@host:1521/service`) or a JDBC Oracle URL. Pure and strict: anything it
// does not understand is refused with the reason rather than guessed, nothing is connected to, and the password is only ever copied into the password field (it is never
// echoed back in a message).

struct ParsedConnection: Equatable {
    var kind: DBKind
    var host = ""
    var port: Int
    var database = ""
    var username = ""
    var password = ""
    var tls: TLSMode?                   // nil: the string says nothing about it
    var oracleUsesSID = false
    var notes: [String] = []            // things that were changed or ignored, said to the user

    /// What was filled, for the screen: never the password itself.
    var summary: String {
        var parts = ["\(kind == .oracle ? "Oracle" : "PostgreSQL")", host.isEmpty ? nil : "\(host):\(port)", database.isEmpty ? nil : database, username.isEmpty ? nil : "user \(username)", password.isEmpty ? nil : "password filled"].compactMap { $0 }
        if let tls { parts.append("TLS " + (tls == .off ? "off" : (tls == .on ? "on (verified)" : "on (not verified)"))) }
        return parts.joined(separator: " · ")
    }
}

enum ConnectionStringError: LocalizedError, Equatable {
    case empty, unknown, noHost, badPort(String), unsupported(String)
    var errorDescription: String? {
        switch self {
        case .empty: return "There is nothing to read."
        case .unknown: return "This is not a PostgreSQL or Oracle connection string. Expected postgresql://user:password@host:5432/database, host=… dbname=…, user/password@host:1521/service or jdbc:oracle:thin:@host:1521/service."
        case .noHost: return "The connection string has no host."
        case let .badPort(p): return "\"\(p)\" is not a valid port (1 to 65535)."
        case let .unsupported(w): return w
        }
    }
}

enum ConnectionString {
    static func parse(_ raw: String) -> Result<ParsedConnection, ConnectionStringError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .failure(.empty) }
        let lower = text.lowercased()
        if lower.hasPrefix("postgresql://") || lower.hasPrefix("postgres://") { return postgresURL(text) }
        if lower.hasPrefix("jdbc:postgresql://") { return postgresURL(String(text.dropFirst(5))) }
        if lower.hasPrefix("jdbc:oracle:") { return oracleJDBC(text) }
        if lower.hasPrefix("mysql") || lower.hasPrefix("mongodb") || lower.hasPrefix("redis") || lower.hasPrefix("sqlserver") || lower.hasPrefix("jdbc:") {
            return .failure(.unsupported("Only PostgreSQL and Oracle connection strings can be used here."))
        }
        if text.contains("=") && !text.contains("@") && !text.contains("://") { return keyValue(text) }
        if text.contains("@") && (text.contains("/") || text.contains(":")) { return oracleEZ(text) }
        return .failure(.unknown)
    }

    // MARK: PostgreSQL

    private static func port(_ s: String?, default d: Int) -> Result<Int, ConnectionStringError> {
        guard let s, !s.isEmpty else { return .success(d) }
        guard let n = Int(s), (1 ... 65535).contains(n) else { return .failure(.badPort(s)) }
        return .success(n)
    }

    private static func tlsFor(sslmode: String, into c: inout ParsedConnection) {
        switch sslmode.lowercased() {
        case "disable": c.tls = TLSMode.off
        case "allow":
            c.tls = TLSMode.off; c.notes.append("sslmode=allow uses TLS only if the server insists: TLS is set to Off here.")
        case "prefer":
            c.tls = .onUnverified; c.notes.append("sslmode=prefer is not an option here: TLS is set to On (don't verify). Choose \"On (verify certificate)\" for a server with a trusted certificate.")
        case "require": c.tls = .onUnverified
        case "verify-ca", "verify-full": c.tls = .on
        default: c.notes.append("sslmode=\(sslmode) is not known and was ignored: check the TLS setting.")
        }
    }

    private static func postgresURL(_ text: String) -> Result<ParsedConnection, ConnectionStringError> {
        guard let schemeEnd = text.range(of: "://") else { return .failure(.unknown) }
        var rest = String(text[schemeEnd.upperBound...])
        var c = ParsedConnection(kind: .postgres, port: 5432)
        var query = ""
        if let q = rest.firstIndex(of: "?") { query = String(rest[rest.index(after: q)...]); rest = String(rest[..<q]) }
        if let h = rest.firstIndex(of: "#") { rest = String(rest[..<h]) }
        var path = ""
        if let slash = rest.firstIndex(of: "/") { path = String(rest[rest.index(after: slash)...]); rest = String(rest[..<slash]) }
        var hostPort = rest
        if let at = rest.lastIndex(of: "@") {
            let userinfo = String(rest[..<at]); hostPort = String(rest[rest.index(after: at)...])
            if let colon = userinfo.firstIndex(of: ":") { c.username = decode(String(userinfo[..<colon])); c.password = decode(String(userinfo[userinfo.index(after: colon)...])) }
            else { c.username = decode(userinfo) }
        }
        // several hosts (host1:5432,host2:5432): the first one
        if hostPort.contains(",") { hostPort = String(hostPort.split(separator: ",").first ?? ""); c.notes.append("The string lists several hosts: the first one is used.") }
        let split = splitHostPort(hostPort)
        c.host = split.host
        switch port(split.port, default: 5432) { case let .success(p): c.port = p; case let .failure(e): return .failure(e) }
        c.database = decode(path)
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init); guard kv.count == 2 else { continue }
            let v = decode(kv[1])
            switch kv[0].lowercased() {
            case "sslmode": tlsFor(sslmode: v, into: &c)
            case "user": if c.username.isEmpty { c.username = v }
            case "password": if c.password.isEmpty { c.password = v }
            case "dbname": if c.database.isEmpty { c.database = v }
            case "host": if c.host.isEmpty { c.host = v }
            case "port": if hostPort.range(of: ":\\d+$", options: .regularExpression) == nil, case let .success(p) = port(v, default: 5432) { c.port = p }
            default: break
            }
        }
        if c.host.isEmpty { return .failure(.noHost) }
        return .success(c)
    }

    private static func splitHostPort(_ s: String) -> (host: String, port: String?) {
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {                               // [::1]:5432
            let host = String(s[s.index(after: s.startIndex) ..< close]); let after = s[s.index(after: close)...]
            return (host, after.hasPrefix(":") ? String(after.dropFirst()) : nil)
        }
        if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") { return (String(s[..<colon]), String(s[s.index(after: colon)...])) }
        return (s, nil)
    }

    private static func decode(_ s: String) -> String { s.removingPercentEncoding ?? s }

    private static func keyValue(_ text: String) -> Result<ParsedConnection, ConnectionStringError> {
        var c = ParsedConnection(kind: .postgres, port: 5432)
        var rest = Substring(text)
        var portText: String?
        while let eq = rest.firstIndex(of: "=") {
            let key = rest[rest.startIndex ..< eq].trimmingCharacters(in: .whitespaces).lowercased()
            var i = rest.index(after: eq)
            while i < rest.endIndex, rest[i] == " " { i = rest.index(after: i) }
            var value = ""
            if i < rest.endIndex, rest[i] == "'" {
                i = rest.index(after: i)
                while i < rest.endIndex, rest[i] != "'" { if rest[i] == "\\", rest.index(after: i) < rest.endIndex { i = rest.index(after: i) }; value.append(rest[i]); i = rest.index(after: i) }
                if i < rest.endIndex { i = rest.index(after: i) }
            } else {
                while i < rest.endIndex, !rest[i].isWhitespace { value.append(rest[i]); i = rest.index(after: i) }
            }
            switch key {
            case "host", "hostaddr": if c.host.isEmpty { c.host = value.split(separator: ",").first.map(String.init) ?? value; if value.contains(",") { c.notes.append("The string lists several hosts: the first one is used.") } }
            case "port": portText = value.split(separator: ",").first.map(String.init) ?? value
            case "dbname": c.database = value
            case "user": c.username = value
            case "password": c.password = value
            case "sslmode": tlsFor(sslmode: value, into: &c)
            default: break
            }
            rest = rest[i...]
        }
        switch port(portText, default: 5432) { case let .success(p): c.port = p; case let .failure(e): return .failure(e) }
        if c.host.isEmpty { return .failure(.noHost) }
        if c.host.hasPrefix("/") { return .failure(.unsupported("A unix socket path cannot be reached from a phone: use the host name or address.")) }
        return .success(c)
    }

    // MARK: Oracle

    /// `user/password@host:port/service`, with an optional `//` after the @.
    private static func oracleEZ(_ text: String) -> Result<ParsedConnection, ConnectionStringError> {
        var c = ParsedConnection(kind: .oracle, port: 1521)
        guard let at = text.lastIndex(of: "@") else { return .failure(.unknown) }
        let cred = String(text[..<at]); var addr = String(text[text.index(after: at)...])
        if let slash = cred.firstIndex(of: "/") { c.username = String(cred[..<slash]); c.password = String(cred[cred.index(after: slash)...]) } else { c.username = cred }
        if addr.hasPrefix("(") { return .failure(.unsupported("A TNS descriptor needs the host, port and service written out: fill them in by hand.")) }
        if addr.hasPrefix("//") { addr = String(addr.dropFirst(2)) }
        return oracleAddress(addr, into: c)
    }

    private static func oracleJDBC(_ text: String) -> Result<ParsedConnection, ConnectionStringError> {
        // jdbc:oracle:thin:[user/password]@//host:port/service  or  @host:port:SID  or  @host:port/service
        guard let at = text.lastIndex(of: "@"), text.lowercased().hasPrefix("jdbc:oracle:thin:") else {
            return .failure(.unsupported("Only jdbc:oracle:thin: URLs can be read (a TNS descriptor needs the host, port and service written out)."))
        }
        var c = ParsedConnection(kind: .oracle, port: 1521)
        let cred = String(text[text.index(text.startIndex, offsetBy: "jdbc:oracle:thin:".count) ..< at])
        if !cred.isEmpty { if let slash = cred.firstIndex(of: "/") { c.username = String(cred[..<slash]); c.password = String(cred[cred.index(after: slash)...]) } else { c.username = cred } }
        var addr = String(text[text.index(after: at)...])
        if addr.hasPrefix("(") { return .failure(.unsupported("A TNS descriptor needs the host, port and service written out: fill them in by hand.")) }
        if addr.hasPrefix("//") { addr = String(addr.dropFirst(2)) }
        else if addr.filter({ $0 == ":" }).count == 2 { c.oracleUsesSID = true }          // host:port:SID
        return oracleAddress(addr, into: c)
    }

    private static func oracleAddress(_ address: String, into start: ParsedConnection) -> Result<ParsedConnection, ConnectionStringError> {
        var c = start
        var addr = address
        if let q = addr.firstIndex(of: "?") { addr = String(addr[..<q]) }
        if c.oracleUsesSID {                                                           // host:port:SID
            let p = addr.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 3 else { return .failure(.unknown) }
            c.host = p[0]; c.database = p[2]
            switch port(p[1], default: 1521) { case let .success(n): c.port = n; case let .failure(e): return .failure(e) }
        } else {
            var service = ""
            if let slash = addr.firstIndex(of: "/") { service = String(addr[addr.index(after: slash)...]); addr = String(addr[..<slash]) }
            let split = splitHostPort(addr)
            c.host = split.host; c.database = service
            switch port(split.port, default: 1521) { case let .success(n): c.port = n; case let .failure(e): return .failure(e) }
        }
        if c.host.isEmpty { return .failure(.noHost) }
        if c.database.isEmpty { c.notes.append("There is no service name in the string: fill it in.") }
        return .success(c)
    }
}

extension DirectDatabase {
    /// Copies what a connection string says into this database; what it does not say is left as it is. The password is returned separately (it lives in the Keychain).
    mutating func apply(_ p: ParsedConnection) {
        kind = p.kind; host = p.host; port = p.port
        if !p.database.isEmpty { database = p.database }
        if !p.username.isEmpty { username = p.username }
        if let t = p.tls { tls = t }
        if p.kind == .oracle { oracleUsesSID = p.oracleUsesSID }
        if name.isEmpty { name = p.database.isEmpty ? p.host : "\(p.database) @ \(p.host)" }
    }
}
