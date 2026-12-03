import XCTest
@testable import MobileDBA

/// F71: reading connection strings.
final class ConnectionStringTests: XCTestCase {
    private func ok(_ s: String, file: StaticString = #filePath, line: UInt = #line) -> ParsedConnection {
        switch ConnectionString.parse(s) { case let .success(p): return p; case let .failure(e): XCTFail("\(s): \(e)", file: file, line: line); return ParsedConnection(kind: .postgres, port: 0) }
    }
    private func fails(_ s: String) -> ConnectionStringError? { if case let .failure(e) = ConnectionString.parse(s) { return e }; return nil }

    func testAFullPostgresURL() {
        let p = ok("postgresql://app:s3cret@db1.example.com:6432/orders?sslmode=verify-full")
        XCTAssertEqual(p.kind, .postgres); XCTAssertEqual(p.host, "db1.example.com"); XCTAssertEqual(p.port, 6432); XCTAssertEqual(p.database, "orders")
        XCTAssertEqual(p.username, "app"); XCTAssertEqual(p.password, "s3cret"); XCTAssertEqual(p.tls, .on)
    }
    func testDefaultsAndTheOtherSchemes() {
        let p = ok("postgres://db1"); XCTAssertEqual(p.port, 5432); XCTAssertEqual(p.database, ""); XCTAssertEqual(p.username, ""); XCTAssertNil(p.tls, "the string says nothing about TLS")
        XCTAssertEqual(ok("POSTGRESQL://u@h/d").host, "h"); XCTAssertEqual(ok("jdbc:postgresql://h:5433/d?user=u&password=p").port, 5433)
    }
    func testPercentEncodingInThePasswordAndNames() {
        let p = ok("postgresql://my%40user:p%40ss%3Aw%2Frd%21@h/my%20db")
        XCTAssertEqual(p.username, "my@user"); XCTAssertEqual(p.password, "p@ss:w/rd!"); XCTAssertEqual(p.database, "my db")
        XCTAssertEqual(ok("postgresql://u:a@b@h/d").host, "h", "the LAST @ separates the credentials from the host")
        XCTAssertEqual(ok("postgresql://u:a@b@h/d").password, "a@b")
    }
    func testIPv6AndSeveralHosts() {
        let v6 = ok("postgresql://u:p@[2001:db8::1]:5433/d"); XCTAssertEqual(v6.host, "2001:db8::1"); XCTAssertEqual(v6.port, 5433)
        XCTAssertEqual(ok("postgresql://u:p@[::1]/d").port, 5432)
        let many = ok("postgresql://u:p@h1:5432,h2:5433/d"); XCTAssertEqual(many.host, "h1"); XCTAssertTrue(many.notes.joined().contains("several hosts"))
    }
    func testSslModesMapToTheTlsChoicesAndSayWhenTheyDoNotFit() {
        XCTAssertEqual(ok("postgresql://h/d?sslmode=disable").tls, TLSMode.off); XCTAssertEqual(ok("postgresql://h/d?sslmode=require").tls, .onUnverified); XCTAssertEqual(ok("postgresql://h/d?sslmode=verify-ca").tls, .on)
        let prefer = ok("postgresql://h/d?sslmode=prefer"); XCTAssertEqual(prefer.tls, .onUnverified); XCTAssertTrue(prefer.notes.joined().contains("sslmode=prefer"))
        XCTAssertTrue(ok("postgresql://h/d?sslmode=allow").notes.joined().contains("allow")); XCTAssertNil(ok("postgresql://h/d?sslmode=banana").tls); XCTAssertTrue(ok("postgresql://h/d?sslmode=banana").notes.joined().contains("not known"))
    }
    func testQueryParametersFillWhatTheURLLeavesOut() {
        let p = ok("postgresql://h:5432/?user=bob&password=pw&dbname=shop"); XCTAssertEqual(p.username, "bob"); XCTAssertEqual(p.password, "pw"); XCTAssertEqual(p.database, "shop")
        XCTAssertEqual(ok("postgresql://alice:x@h/real?user=bob").username, "alice", "the URL's own value wins")
    }
    func testLibpqKeyValue() {
        let p = ok("host=db1 port=6432 dbname=orders user=app password='p w\\'d' sslmode=require")
        XCTAssertEqual(p.host, "db1"); XCTAssertEqual(p.port, 6432); XCTAssertEqual(p.database, "orders"); XCTAssertEqual(p.username, "app"); XCTAssertEqual(p.password, "p w'd"); XCTAssertEqual(p.tls, .onUnverified)
        XCTAssertEqual(ok("host=h dbname=d").port, 5432)
        XCTAssertEqual(fails("host=/var/run/postgresql dbname=d"), .unsupported("A unix socket path cannot be reached from a phone: use the host name or address."))
    }
    func testOracleEasyConnect() {
        let p = ok("scott/tiger@db1.example.com:1522/ORCLPDB1")
        XCTAssertEqual(p.kind, .oracle); XCTAssertEqual(p.host, "db1.example.com"); XCTAssertEqual(p.port, 1522); XCTAssertEqual(p.database, "ORCLPDB1"); XCTAssertEqual(p.username, "scott"); XCTAssertEqual(p.password, "tiger")
        XCTAssertEqual(ok("scott/tiger@//db1/SVC").port, 1521); XCTAssertEqual(ok("scott@db1:1521/SVC").password, "")
        XCTAssertTrue(ok("scott/tiger@db1:1521").notes.joined().contains("no service name"))
        XCTAssertEqual(ok("sys/p@[::1]:1521/X").host, "::1")
    }
    func testOracleJDBC() {
        let a = ok("jdbc:oracle:thin:@//db1:1521/ORCLPDB1"); XCTAssertEqual(a.kind, .oracle); XCTAssertEqual(a.database, "ORCLPDB1"); XCTAssertFalse(a.oracleUsesSID)
        let sid = ok("jdbc:oracle:thin:@db1:1521:ORCL"); XCTAssertTrue(sid.oracleUsesSID); XCTAssertEqual(sid.database, "ORCL"); XCTAssertEqual(sid.host, "db1")
        let withUser = ok("jdbc:oracle:thin:scott/tiger@//db1:1521/SVC"); XCTAssertEqual(withUser.username, "scott"); XCTAssertEqual(withUser.password, "tiger")
        XCTAssertNotNil(fails("jdbc:oracle:thin:@(DESCRIPTION=(ADDRESS=(HOST=x)))")); XCTAssertNotNil(fails("scott/tiger@(DESCRIPTION=(ADDRESS=(HOST=x)))")); XCTAssertNotNil(fails("jdbc:oracle:oci:@x"))
    }
    func testRefusalsSayWhy() {
        XCTAssertEqual(fails(""), .empty); XCTAssertEqual(fails("   \n"), .empty); XCTAssertEqual(fails("hello world"), .unknown)
        XCTAssertEqual(fails("postgresql:///d"), .noHost); XCTAssertEqual(fails("postgresql://h:99999/d"), .badPort("99999")); XCTAssertEqual(fails("postgresql://h:abc/d"), .badPort("abc")); XCTAssertEqual(fails("postgresql://h:0/d"), .badPort("0"))
        for other in ["mysql://u:p@h/d", "mongodb://h/d", "redis://h", "jdbc:mysql://h/d", "sqlserver://h"] { if case .unsupported = fails(other) {} else { XCTFail(other) } }
        XCTAssertTrue(ConnectionStringError.unknown.localizedDescription.contains("postgresql://"))
    }
    func testWhitespaceAroundIsIgnored() { XCTAssertEqual(ok("  \n postgresql://u:p@h/d \n").host, "h") }
    func testTheSummaryNeverShowsThePassword() {
        let p = ok("postgresql://app:topsecret@h:5432/d?sslmode=require")
        XCTAssertFalse(p.summary.contains("topsecret")); XCTAssertTrue(p.summary.contains("password filled")); XCTAssertTrue(p.summary.contains("h:5432") && p.summary.contains("user app"), p.summary)
    }
    func testApplyingFillsTheDraftAndKeepsWhatIsNotSaid() {
        var d = DirectDatabase(); d.name = "Mine"; d.username = "keep"; d.database = "keepdb"; d.tls = .on
        d.apply(ok("postgresql://h:6000"))
        XCTAssertEqual(d.host, "h"); XCTAssertEqual(d.port, 6000); XCTAssertEqual(d.username, "keep"); XCTAssertEqual(d.database, "keepdb"); XCTAssertEqual(d.tls, .on); XCTAssertEqual(d.name, "Mine")
        var o = DirectDatabase(); o.apply(ok("scott/tiger@db1:1521/SVC")); XCTAssertEqual(o.kind, .oracle); XCTAssertEqual(o.name, "SVC @ db1"); XCTAssertEqual(o.username, "scott")
    }
}
