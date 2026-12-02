import XCTest
import PostgresNIO
@testable import MobileDBA

/// F35 against a real PostgreSQL with a crafted pg_hba.conf (TEST_RUNNER_HOLD_HBA=1, HBA_PORT, HBA_DIR = the data directory; the rules are the ones in the
/// header of HBAIntegrationTests.rulesFile). The most important test asks "which rule decides?" for several users and then really connects as each of them:
/// the answer must be what the server does.
final class HBAIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    static let rulesFile = """
    # MobileDBA F35 test rules
    local   all      all                       trust
    host    all      postgres     127.0.0.1/32 trust
    host    all      hba_blocked  127.0.0.1/32 reject
    host    hba_db   hba_pw       127.0.0.1/32 scram-sha-256
    host    all      hba_trust    127.0.0.0/8  trust
    hostssl all      hba_ssl      127.0.0.1/32 trust
    host    all      all          127.0.0.1/32 scram-sha-256
    host    all      hba_late     127.0.0.1/32 trust
    host    all      hba_open     10.0.0.0/8   trust
    host    all      all          ::1/128      trust

    """

    private func db(user: String) throws -> DirectDatabase {
        guard env["HOLD_HBA"] != nil, let port = env["HBA_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_HBA / HBA_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "hba"
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try db(user: "postgres")
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func rules() async throws -> [HBARule] { try await DirectBackend(db: try db(user: "postgres"), password: "x").hbaRules() }

    override func setUp() async throws {
        _ = try db(user: "postgres")
        for r in ["hba_blocked", "hba_pw", "hba_trust", "hba_ssl", "hba_late", "hba_open"] { try? await exec("DROP ROLE IF EXISTS \(r)") }
        try? await exec("DROP DATABASE IF EXISTS hba_db")
        try await exec("CREATE DATABASE hba_db")
        for r in ["hba_blocked", "hba_trust", "hba_ssl", "hba_late", "hba_open"] { try await exec("CREATE ROLE \(r) LOGIN") }
        try await exec("CREATE ROLE hba_pw LOGIN PASSWORD 'pwpw-pwpw'")
    }
    override func tearDown() async throws {
        guard env["HOLD_HBA"] != nil else { return }
        for r in ["hba_blocked", "hba_pw", "hba_trust", "hba_ssl", "hba_late", "hba_open"] { try? await exec("DROP ROLE IF EXISTS \(r)") }
        try? await exec("DROP DATABASE IF EXISTS hba_db")
    }

    // MARK: the view

    func testTheRulesAreReadInOrderWithTheirAddresses() async throws {
        let r = try await rules()
        XCTAssertEqual(r.map(\.line), Array(2 ... 11), "the comment is line 1")
        XCTAssertEqual(r.first?.type, "local")
        XCTAssertEqual(r[2].users, ["hba_blocked"]); XCTAssertEqual(r[2].method, "reject")
        XCTAssertEqual(r[3].databases, ["hba_db"]); XCTAssertEqual(r[3].addressText, "127.0.0.1/32")
        XCTAssertEqual(r[4].addressText, "127.0.0.0/8")
        XCTAssertEqual(r[9].addressText, "::1/128")
        // the server itself says line 7 (hostssl) can never match because this server has SSL switched off: it is listed as not usable
        XCTAssertEqual(r.filter { !$0.isValid }.map(\.line), [7])
        XCTAssertEqual(r.first { $0.line == 7 }?.error, "hostssl record cannot match because SSL is disabled")
    }

    // MARK: the answer is what the server does

    func testWhichRuleDecidesIsWhatTheServerReallyDoes() async throws {
        let all = try await rules()
        struct Case { let user: String; let database: String; let password: String; let line: Int; let succeeds: Bool }
        let cases = [
            Case(user: "postgres", database: "postgres", password: "anything", line: 3, succeeds: true),               // trust
            Case(user: "hba_blocked", database: "postgres", password: "anything", line: 4, succeeds: false),           // reject
            Case(user: "hba_pw", database: "hba_db", password: "pwpw-pwpw", line: 5, succeeds: true),                  // scram, right password
            Case(user: "hba_pw", database: "hba_db", password: "wrong-wrong", line: 5, succeeds: false),               // scram, wrong password
            Case(user: "hba_pw", database: "postgres", password: "pwpw-pwpw", line: 8, succeeds: true),                // line 5 is for hba_db only: line 8
            Case(user: "hba_trust", database: "postgres", password: "anything", line: 6, succeeds: true),              // trust from 127/8
            Case(user: "hba_ssl", database: "postgres", password: "anything", line: 8, succeeds: false),               // hostssl does not apply without SSL: scram, no password set
            Case(user: "hba_late", database: "postgres", password: "anything", line: 8, succeeds: false),              // its own trust rule (line 9) is never reached
            Case(user: "no_such_user", database: "postgres", password: "anything", line: 8, succeeds: false),          // unknown user: scram
        ]
        for c in cases {
            let probe = ConnectionProbe(kind: .host, database: c.database, user: c.user, address: "127.0.0.1")
            guard case let .matched(rule) = HBA.match(all, probe) else { XCTFail("\(c.user): no definite rule"); continue }
            XCTAssertEqual(rule.line, c.line, "\(c.user) -> \(c.database): which rule")
            var d = try db(user: c.user); d.database = c.database
            var connected = false
            do { _ = try await PostgresDirect.withConnection(d, password: c.password) { _ in 1 }; connected = true } catch {}
            XCTAssertEqual(connected, c.succeeds, "\(c.user) -> \(c.database) with the password \(c.password): the server \(connected ? "let it in" : "refused it"); the rule on line \(rule.line) says \(rule.method ?? "?")")
            // and the prediction in words agrees with the method
            let words = HBA.sentence(.matched(rule))
            switch rule.method ?? "" {
            case "reject": XCTAssertTrue(words.contains("rejected") && !connected)
            case "trust": XCTAssertTrue(words.contains("without a password") && connected)
            default: XCTAssertTrue(words.contains(rule.method ?? "?"))
            }
        }
    }

    func testAnAddressNoRuleCoversIsRefusedBecauseNoRuleMatches() async throws {
        let all = try await rules()
        XCTAssertEqual(HBA.match(all, ConnectionProbe(kind: .host, database: "postgres", user: "app", address: "192.168.9.9")), .noRule)
        guard case let .matched(open) = HBA.match(all, ConnectionProbe(kind: .host, database: "postgres", user: "hba_open", address: "10.9.9.9")) else { return XCTFail("hba_open") }
        XCTAssertEqual(open.line, 10); XCTAssertEqual(open.method, "trust")
        guard case let .matched(v6) = HBA.match(all, ConnectionProbe(kind: .host, database: "postgres", user: "anyone", address: "::1")) else { return XCTFail("ipv6") }
        XCTAssertEqual(v6.line, 11)
    }

    // MARK: what is wrong with them

    func testTheFindingsOnTheRealRules() async throws {
        let f = HBA.findings(try await rules())
        func has(_ line: Int, _ text: String) -> Bool { f.contains { $0.line == line && $0.text.contains(text) } }
        XCTAssertTrue(has(9, "can never be used: line 8"), "hba_late's trust rule sits behind the catch-all on line 8:\n" + f.map(\.text).joined(separator: "\n"))
        XCTAssertTrue(has(10, "without a password"), "trust from 10.0.0.0/8")
        XCTAssertTrue(has(2, "local trust"))
        XCTAssertFalse(f.contains { $0.line == 3 || $0.line == 6 }, "trust from the machine itself is not an alarm")
        XCTAssertEqual(f.first?.severity, .critical, "worst first")
    }

    func testALineThatIsNotValidShowsUpWithTheServersOwnReason() async throws {
        let dir = try XCTUnwrap(env["HBA_DIR"])
        let path = dir + "/pg_hba.conf"
        defer {
            try? Self.rulesFile.write(toFile: path, atomically: true, encoding: .utf8)
            Task { try? await self.exec("SELECT pg_reload_conf()") }
        }
        try (Self.rulesFile + "host    all      all          192.168.0.0/16 nosuchmethod\n").write(toFile: path, atomically: true, encoding: .utf8)
        try await exec("SELECT pg_reload_conf()")
        try await Task.sleep(nanoseconds: 700_000_000)
        let r = try await rules()
        let bad = try XCTUnwrap(r.first { $0.line == 12 }, "the view lists the line that is not valid")
        XCTAssertFalse(bad.isValid)
        XCTAssertTrue(bad.error?.contains("nosuchmethod") == true, bad.error ?? "nil")
        let f = HBA.findings(r)
        XCTAssertTrue(f.contains { $0.line == 12 && $0.severity == .critical && $0.text.contains("is ignored by the server") })
        XCTAssertTrue(f.contains { $0.line == 7 && $0.text.contains("SSL is disabled") }, "and the hostssl rule on a server without SSL is called out too")
        // the connection decisions still follow the valid lines
        guard case let .matched(m) = HBA.match(r, ConnectionProbe(kind: .host, database: "postgres", user: "hba_trust", address: "127.0.0.1")) else { return XCTFail("match") }
        XCTAssertEqual(m.line, 6)
    }

    func testAUserWhoMayNotReadTheRulesIsToldWhatToGrant() async throws {
        // hba_trust is an ordinary login (trusted from this address): not a superuser, so it may not read the view
        do { _ = try await DirectBackend(db: try db(user: "hba_trust"), password: "x").hbaRules(); XCTFail("a plain user may not read pg_hba_file_rules") }
        catch { XCTAssertTrue("\(error)".contains("GRANT EXECUTE ON FUNCTION pg_hba_file_rules()"), "\(error)") }
    }
}
