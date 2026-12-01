import Foundation

enum APIError: LocalizedError {
    case notConfigured
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Set the gateway URL and token in Settings."
        case let .http(code, detail): return "Gateway error \(code): \(detail)"
        }
    }
}

@MainActor
final class Settings: ObservableObject {
    @Published var baseURL: String {
        didSet { UserDefaults.standard.set(baseURL, forKey: "baseURL") }
    }
    @Published var token: String {
        didSet { Keychain.set(token, for: "apiToken") }
    }
    /// Databases the user added in Settings, reached directly (no gateway). Their passwords are in the Keychain, not here.
    @Published private(set) var databases: [DirectDatabase] = []

    var gatewayConfigured: Bool { !baseURL.isEmpty && !token.isEmpty }

    init() {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "resetDirectDatabases") {  // UI tests: start from no saved databases
            for db in Self.loadDatabases() { Keychain.delete(db.keychainAccount) }
            UserDefaults.standard.removeObject(forKey: Self.databasesKey)
        }
        #endif
        databases = Self.loadDatabases()
        baseURL = UserDefaults.standard.string(forKey: "baseURL") ?? ""
        #if DEBUG
        // Demo / UI-test hook (debug builds only): launch with `-debugToken <token>` to preload the Keychain.
        if let t = UserDefaults.standard.string(forKey: "debugToken"), !t.isEmpty { Keychain.set(t, for: "apiToken") }
        // Same, via environment (devicectl: DEVICECTL_CHILD_MOBILE_DBA_BASE_URL / _TOKEN). Unlike the launch arguments above,
        // these are remembered, so opening the app from the home screen later still finds the gateway.
        let env = ProcessInfo.processInfo.environment
        if let url = env["MOBILE_DBA_BASE_URL"], !url.isEmpty {
            baseURL = url
            UserDefaults.standard.set(url, forKey: "baseURL")
        }
        if let t = env["MOBILE_DBA_TOKEN"], !t.isEmpty { Keychain.set(t, for: "apiToken") }
        #endif
        token = Keychain.get("apiToken") ?? ""
    }

    // MARK: direct databases

    private static let databasesKey = "directDatabases"

    private static func loadDatabases() -> [DirectDatabase] {
        guard let data = UserDefaults.standard.data(forKey: databasesKey),
              let list = try? JSONDecoder().decode([DirectDatabase].self, from: data) else { return [] }
        return list
    }

    private func persistDatabases() {
        if let data = try? JSONEncoder().encode(databases) { UserDefaults.standard.set(data, forKey: Self.databasesKey) }
    }

    func password(for db: DirectDatabase) -> String { Keychain.get(db.keychainAccount) ?? "" }

    /// Adds or updates a database. The password goes to the Keychain; everything else to UserDefaults.
    func save(_ db: DirectDatabase, password: String) {
        Keychain.set(password, for: db.keychainAccount)
        if let i = databases.firstIndex(where: { $0.id == db.id }) { databases[i] = db } else { databases.append(db) }
        persistDatabases()
    }

    func delete(_ db: DirectDatabase) {
        Keychain.delete(db.keychainAccount)
        databases.removeAll { $0.id == db.id }
        persistDatabases()
    }

    /// Where the data for this target comes from: straight from its database, or through the gateway.
    func backend(for target: Target) -> Backend {
        if target.id.hasPrefix(DirectDatabase.targetPrefix),
           let db = databases.first(where: { $0.targetId == target.id }) {
            return DirectBackend(db: db, password: password(for: db))
        }
        return GatewayBackend(client: APIClient(baseURL: baseURL, token: token), targetId: target.id)
    }
}

struct APIClient {
    let baseURL: String
    let token: String

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    private func request(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        guard !baseURL.isEmpty, !token.isEmpty, let url = URL(string: baseURL + path) else {
            throw APIError.notConfigured
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            throw APIError.http(http.statusCode, detail ?? "unknown")
        }
        return data
    }

    func registerDevice(token: String, sandbox: Bool) async throws {
        struct Body: Encodable { let token: String; let sandbox: Bool }
        let body = try Self.encoder.encode(Body(token: token, sandbox: sandbox))
        _ = try await request("/api/devices", method: "PUT", body: body)
    }

    func targets() async throws -> [Target] {
        try Self.decoder.decode([Target].self, from: await request("/api/targets"))
    }

    func sessions(target: String, state: String? = nil, minSeconds: Int = 0) async throws -> [DBSession] {
        var path = "/api/targets/\(target)/sessions?min_seconds=\(minSeconds)"
        if let state { path += "&state=\(state.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? state)" }
        return try Self.decoder.decode([DBSession].self, from: await request(path))
    }

    func longRunning(target: String, minSeconds: Int) async throws -> [DBSession] {
        try Self.decoder.decode(
            [DBSession].self,
            from: await request("/api/targets/\(target)/long-running?min_seconds=\(minSeconds)")
        )
    }

    func lockTree(target: String) async throws -> [LockNode] {
        try Self.decoder.decode([LockNode].self, from: await request("/api/targets/\(target)/lock-tree"))
    }

    func waitEvents(target: String, samples: Int, intervalMs: Int) async throws -> WaitSummary {
        let path = "/api/targets/\(target)/wait-events?samples=\(samples)&interval_ms=\(intervalMs)"
        return try Self.decoder.decode(WaitSummary.self, from: await request(path))
    }

    func replication(target: String) async throws -> ReplicationStatus {
        try Self.decoder.decode(ReplicationStatus.self, from: await request("/api/targets/\(target)/replication"))
    }

    func topSql(target: String, orderBy: SqlOrder, limit: Int = 25) async throws -> TopSql {
        let path = "/api/targets/\(target)/top-sql?order_by=\(orderBy.rawValue)&limit=\(limit)"
        return try Self.decoder.decode(TopSql.self, from: await request(path))
    }

    func blocking(target: String) async throws -> [DBSession] {
        try Self.decoder.decode([DBSession].self, from: await request("/api/targets/\(target)/blocking"))
    }

    /// Registers this phone's approval key. Needs the one-time code an admin issued for this user.
    func enrollKey(code: String, publicKey: String, label: String) async throws -> String {
        struct Body: Encodable { let code: String; let publicKey: String; let label: String }
        struct Reply: Decodable { let keyId: String }
        let body = try Self.encoder.encode(Body(code: code, publicKey: publicKey, label: label))
        let data = try await request("/api/me/keys", method: "POST", body: body)
        return try Self.decoder.decode(Reply.self, from: data).keyId
    }

    func killChallenge(target: String, sessionID: String, mode: KillMode) async throws -> KillChallenge {
        struct Body: Encodable { let mode: KillMode }
        let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        let data = try await request("/api/targets/\(target)/sessions/\(encoded)/kill-challenge", method: "POST",
                                     body: try Self.encoder.encode(Body(mode: mode)))
        return try Self.decoder.decode(KillChallenge.self, from: data)
    }

    func kill(target: String, sessionID: String, mode: KillMode, dryRun: Bool, proof: KillProof? = nil) async throws -> KillResult {
        let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        let body = try Self.encoder.encode(KillRequest(mode: mode, confirm: !dryRun, dryRun: dryRun, proof: proof))
        let data = try await request("/api/targets/\(target)/sessions/\(encoded)/kill", method: "POST", body: body)
        return try Self.decoder.decode(KillResult.self, from: data)
    }
}
