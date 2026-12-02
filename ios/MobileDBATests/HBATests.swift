import XCTest
@testable import MobileDBA

/// F35: matching a connection against pg_hba rules, the rules that can never be used, and what is wrong with a set of rules. Pure; the real view and
/// real connections are in HBAIntegrationTests.
final class HBATests: XCTestCase {
    private func rule(_ line: Int, _ type: String, db: [String] = ["all"], user: [String] = ["all"], address: String? = nil, netmask: String? = nil,
                      method: String = "scram-sha-256", error: String? = nil) -> HBARule {
        HBARule(line: line, type: error == nil ? type : nil, databases: db, users: user, address: address, netmask: netmask, method: method, options: [], error: error)
    }
    private func probe(_ kind: ConnectionProbe.Kind = .host, db: String = "shop", user: String = "app", ip: String = "10.1.2.3", replication: Bool = false) -> ConnectionProbe {
        ConnectionProbe(kind: kind, database: db, user: user, address: ip, replication: replication)
    }
    private func line(_ r: HBAResult) -> Int? { if case let .matched(x) = r { return x.line }; return nil }

    // MARK: addresses

    func testAddressesAndNetworks() {
        XCTAssertEqual(HBA.ipv4("10.0.0.5"), 0x0A000005)
        for bad in ["10.0.0", "10.0.0.256", "a.b.c.d", "", "10.0.0.5.1", "10..0.5"] { XCTAssertNil(HBA.ipv4(bad), bad) }
        XCTAssertNotNil(HBA.ipv6("::1")); XCTAssertNotNil(HBA.ipv6("2001:db8::1")); XCTAssertNil(HBA.ipv6("10.0.0.1")); XCTAssertNil(HBA.ipv6("not-an-address"))
        XCTAssertEqual(HBA.prefixLength(netmask: "255.255.255.0"), 24)
        XCTAssertEqual(HBA.prefixLength(netmask: "255.255.255.255"), 32)
        XCTAssertEqual(HBA.prefixLength(netmask: "0.0.0.0"), 0)
        XCTAssertNil(HBA.prefixLength(netmask: "255.0.255.0"), "not a netmask")
        XCTAssertEqual(HBA.prefixLength(netmask: "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), 128)
        XCTAssertEqual(HBA.contains(network: "10.0.0.0", bits: 8, ip: "10.200.3.4"), true)
        XCTAssertEqual(HBA.contains(network: "10.0.0.0", bits: 8, ip: "11.0.0.1"), false)
        XCTAssertEqual(HBA.contains(network: "192.168.1.0", bits: 25, ip: "192.168.1.127"), true)
        XCTAssertEqual(HBA.contains(network: "192.168.1.0", bits: 25, ip: "192.168.1.128"), false)
        XCTAssertEqual(HBA.contains(network: "0.0.0.0", bits: 0, ip: "8.8.8.8"), true)
        XCTAssertEqual(HBA.contains(network: "2001:db8::", bits: 32, ip: "2001:db8:ffff::1"), true)
        XCTAssertEqual(HBA.contains(network: "2001:db8::", bits: 32, ip: "2001:db9::1"), false)
        XCTAssertNil(HBA.contains(network: "10.0.0.0", bits: 8, ip: "::1"), "different families")
        XCTAssertNil(HBA.contains(network: "10.0.0.0", bits: 40, ip: "10.0.0.1"))
        XCTAssertTrue(HBA.isLoopback("127.0.0.1")); XCTAssertTrue(HBA.isLoopback("127.9.9.9")); XCTAssertTrue(HBA.isLoopback("::1"))
        XCTAssertFalse(HBA.isLoopback("10.0.0.1")); XCTAssertFalse(HBA.isLoopback("::2"))
        XCTAssertEqual(rule(1, "host", address: "10.0.0.0", netmask: "255.0.0.0").addressText, "10.0.0.0/8")
        XCTAssertEqual(rule(1, "host", address: "all").addressText, "all")
        XCTAssertNil(rule(1, "local").addressText)
    }

    // MARK: which rule decides

    func testTheFirstMatchingRuleDecidesWhateverComesAfter() {
        let rules = [rule(1, "host", user: ["app"], address: "10.0.0.0", netmask: "255.0.0.0", method: "reject"),
                     rule(2, "host", address: "10.0.0.0", netmask: "255.0.0.0", method: "scram-sha-256"), rule(3, "host", address: "all", method: "trust")]
        XCTAssertEqual(line(HBA.match(rules, probe(user: "app"))), 1, "reject comes first and ends it")
        XCTAssertEqual(line(HBA.match(rules, probe(user: "other"))), 2)
        XCTAssertEqual(line(HBA.match(rules, probe(user: "app", ip: "192.168.0.1"))), 3, "outside 10/8 falls to the last rule")
    }

    func testTheConnectionTypeDecidesWhichRulesApply() {
        let rules = [rule(1, "local", method: "peer"), rule(2, "hostssl", method: "cert"), rule(3, "hostnossl", method: "reject"), rule(4, "host", address: "all", method: "md5")]
        XCTAssertEqual(line(HBA.match(rules, probe(.local))), 1)
        XCTAssertEqual(line(HBA.match(rules, probe(.hostssl))), 2)
        XCTAssertEqual(line(HBA.match(rules, probe(.host))), 3)
        XCTAssertEqual(line(HBA.match([rule(1, "host", address: "all", method: "md5")], probe(.hostssl))), 4 - 3, "host covers both with and without SSL")
        XCTAssertEqual(HBA.match([rule(1, "local")], probe(.host)), .noRule)
        XCTAssertEqual(HBA.match([rule(1, "host", address: "all")], probe(.local)), .noRule)
    }

    func testDatabaseAndUserMatching() {
        let rules = [rule(1, "host", db: ["sameuser"], user: ["all"], address: "all", method: "trust"),
                     rule(2, "host", db: ["shop", "dwh"], user: ["app", "ana"], address: "all", method: "md5"),
                     rule(3, "host", db: ["replication"], user: ["repl"], address: "all", method: "scram-sha-256"),
                     rule(4, "host", db: ["all"], user: ["all"], address: "all", method: "reject")]
        XCTAssertEqual(line(HBA.match(rules, probe(db: "app", user: "app"))), 1, "sameuser")
        XCTAssertEqual(line(HBA.match(rules, probe(db: "dwh", user: "ana"))), 2)
        XCTAssertEqual(line(HBA.match(rules, probe(db: "dwh", user: "bob"))), 4)
        XCTAssertEqual(line(HBA.match(rules, probe(user: "repl", replication: true))), 3, "a replication connection matches the replication entry")
        XCTAssertEqual(line(HBA.match(rules, probe(db: "shop", user: "app", replication: true))), nil, "all does not cover replication")
        XCTAssertEqual(HBA.match([rule(1, "host", db: ["all"], address: "all")], probe(user: "repl", replication: true)), .noRule)
    }

    func testWhatCannotBeSettledIsSaidAndNothingAfterItIsGuessed() {
        let group = [rule(1, "host", user: ["+analysts"], address: "all", method: "md5"), rule(2, "host", address: "all", method: "reject")]
        guard case let .cannotTell(r, why) = HBA.match(group, probe()) else { return XCTFail("a group cannot be settled here") }
        XCTAssertEqual(r.line, 1); XCTAssertTrue(why.contains("+analysts"), why)
        XCTAssertTrue(HBA.sentence(.cannotTell(r, why: why)).contains("The rules after it were not looked at."))
        for addr in ["samehost", "samenet", "db.example.com"] {
            guard case .cannotTell = HBA.match([rule(1, "host", address: addr)], probe()) else { return XCTFail(addr) }
        }
        guard case .cannotTell = HBA.match([rule(1, "host", db: ["samerole"], address: "all")], probe()) else { return XCTFail("samerole") }
        guard case .cannotTell = HBA.match([rule(1, "hostgssenc", address: "all")], probe()) else { return XCTFail("gss") }
        // a rule that certainly does not match is skipped, so a later rule can still decide
        let skip = [rule(1, "host", user: ["+analysts"], address: "10.0.0.0", netmask: "255.0.0.0"), rule(2, "host", address: "all", method: "reject")]
        XCTAssertEqual(line(HBA.match(skip, probe(ip: "192.168.1.1"))), 2, "the group rule is for another network: it cannot apply")
        guard case .cannotTell = HBA.match([rule(1, "host", address: "10.0.0.0", netmask: "255.0.0.0")], probe(ip: "")) else { return XCTFail("no address given") }
    }

    func testInvalidLinesAreIgnoredAsTheServerIgnoresThem() {
        let rules = [rule(1, "host", error: "invalid authentication method \"nope\""), rule(2, "host", address: "all", method: "md5")]
        XCTAssertEqual(line(HBA.match(rules, probe())), 2)
    }

    func testTheSentences() {
        XCTAssertTrue(HBA.sentence(.noRule).contains("no pg_hba.conf entry"))
        XCTAssertEqual(HBA.sentence(.matched(rule(4, "host", method: "reject"))), "Line 4 decides it: the connection is rejected.")
        XCTAssertEqual(HBA.sentence(.matched(rule(5, "host", method: "trust"))), "Line 5 decides it: allowed without a password.")
        XCTAssertEqual(HBA.sentence(.matched(rule(6, "host", method: "scram-sha-256"))), "Line 6 decides it: the client must authenticate with scram-sha-256.")
        XCTAssertTrue(HBA.sentence(.matched(rule(7, "local", method: "peer"))).contains("operating-system user"))
    }

    // MARK: rules that can never be used

    func testWhenOneRuleCoversAnother() {
        let all = rule(1, "host", address: "all")
        XCTAssertTrue(HBA.covers(all, rule(2, "host", db: ["shop"], user: ["app"], address: "10.0.0.0", netmask: "255.0.0.0")))
        XCTAssertTrue(HBA.covers(rule(1, "host", address: "all"), rule(2, "hostssl", address: "all")), "host covers hostssl")
        XCTAssertFalse(HBA.covers(rule(1, "hostssl", address: "all"), rule(2, "host", address: "all")), "hostssl does not cover host")
        XCTAssertFalse(HBA.covers(rule(1, "host", address: "all"), rule(2, "local")))
        XCTAssertFalse(HBA.covers(rule(1, "host", db: ["all"], address: "all"), rule(2, "host", db: ["replication"], address: "all")), "all does not cover replication")
        XCTAssertTrue(HBA.covers(rule(1, "host", db: ["shop", "dwh"], user: ["app", "ana"], address: "all"), rule(2, "host", db: ["shop"], user: ["ana"], address: "all")))
        XCTAssertFalse(HBA.covers(rule(1, "host", db: ["shop"], address: "all"), rule(2, "host", db: ["shop", "dwh"], address: "all")), "the later one also names dwh")
        XCTAssertTrue(HBA.covers(rule(1, "host", address: "10.0.0.0", netmask: "255.0.0.0"), rule(2, "host", address: "10.1.0.0", netmask: "255.255.0.0")))
        XCTAssertFalse(HBA.covers(rule(1, "host", address: "10.1.0.0", netmask: "255.255.0.0"), rule(2, "host", address: "10.0.0.0", netmask: "255.0.0.0")), "a smaller network does not cover a bigger one")
        XCTAssertFalse(HBA.covers(rule(1, "host", address: "10.0.0.0", netmask: "255.0.0.0"), rule(2, "host", address: "11.0.0.0", netmask: "255.0.0.0")))
        XCTAssertFalse(HBA.covers(rule(1, "host", address: "db.example.com"), rule(2, "host", address: "10.0.0.1", netmask: "255.255.255.255")), "a host name cannot be judged")
        XCTAssertTrue(HBA.covers(rule(1, "local"), rule(2, "local", db: ["shop"], user: ["app"])))
        XCTAssertFalse(HBA.covers(rule(1, "host", error: "bad", ), rule(2, "host", address: "all")), "an invalid line covers nothing")
    }

    // MARK: findings

    func testFindings() {
        let rules = [rule(1, "local", method: "trust"),
                     rule(2, "host", address: "10.0.0.0", netmask: "255.0.0.0", method: "trust"),
                     rule(3, "host", address: "127.0.0.1", netmask: "255.255.255.255", method: "trust"),
                     rule(4, "host", user: ["bill"], address: "192.168.0.0", netmask: "255.255.0.0", method: "password"),
                     rule(5, "hostssl", user: ["old"], address: "192.168.0.0", netmask: "255.255.0.0", method: "md5"),
                     rule(6, "host", address: "0.0.0.0", netmask: "0.0.0.0", method: "scram-sha-256"),
                     rule(7, "host", user: ["late"], address: "10.5.0.0", netmask: "255.255.0.0", method: "scram-sha-256"),
                     rule(8, "host", address: "all", method: "reject"),
                     rule(9, "host", error: "invalid authentication method \"nope\"")]
        let f = HBA.findings(rules)
        func has(_ line: Int, _ sev: Severity, _ text: String) -> Bool { f.contains { $0.line == line && $0.severity == sev && $0.text.contains(text) } }
        XCTAssertTrue(has(9, .critical, "is ignored by the server"))
        XCTAssertTrue(has(2, .critical, "without a password"), "trust from a network is critical")
        XCTAssertTrue(has(4, .critical, "clear text"))
        XCTAssertTrue(has(1, .warning, "local trust"))
        XCTAssertTrue(has(5, .warning, "md5 is deprecated"))
        XCTAssertTrue(has(6, .warning, "open to every address"))
        XCTAssertTrue(has(6, .warning, "without SSL"))
        XCTAssertTrue(has(7, .warning, "can never be used: line 2"), f.map(\.text).joined(separator: "\n"))
        XCTAssertFalse(f.contains { $0.line == 3 }, "trust from the machine itself is not an alarm")
        XCTAssertFalse(f.contains { $0.line == 8 }, "a reject is the safe rule")
        XCTAssertEqual(f.prefix(4).map(\.severity), [.critical, .critical, .critical, .warning].prefix(4).map { $0 }, "worst first")
        XCTAssertTrue(HBA.findings([rule(1, "hostssl", address: "10.0.0.0", netmask: "255.0.0.0", method: "scram-sha-256"), rule(2, "host", address: "all", method: "reject")]).isEmpty, "a clean set has no findings")
    }
}
