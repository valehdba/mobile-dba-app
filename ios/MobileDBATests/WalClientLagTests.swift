import XCTest
@testable import MobileDBA

/// A client that streams WAL without applying it (pg_receivewal, Barman, a backup or archiving tool) is not a standby. Found on a real server: it showed as
/// "A standby is 1h 57m behind", because it flushes only when a whole WAL segment is complete and never reports a replay position.
final class WalClientLagTests: XCTestCase {
    private func row(_ name: String, replayBytes: Int64?, write: Double? = 1, flush: Double? = 7_000, replay: Double? = 7_100, writeBytes: Int64? = 0, state: String = "streaming") -> Analysis.ReplicaRow {
        Analysis.ReplicaRow(name: name, client: "10.0.0.9", state: state, syncState: "async", sentLagBytes: 0, writeLagBytes: writeBytes, flushLagBytes: 16_000_000,
                            replayLagBytes: replayBytes, writeLagSeconds: write, flushLagSeconds: flush, replayLagSeconds: replay)
    }

    func testAWalStreamingClientIsNotJudgedByItsFlushOrReplayLag() {
        let (sev, issues) = Analysis.assess(row("pg_receivewal", replayBytes: nil))
        XCTAssertEqual(sev, .ok, issues.joined(separator: "; "))
        XCTAssertTrue(issues.isEmpty)
    }

    func testARealStandbyThatIsBehindIsStillFlagged() {
        let (sev, issues) = Analysis.assess(row("standby1", replayBytes: 50_000_000))
        XCTAssertEqual(sev, .critical, issues.joined(separator: "; "))
        XCTAssertFalse(issues.isEmpty)
        XCTAssertEqual(Analysis.assess(row("standby1", replayBytes: 0, write: 0.1, flush: 0.2, replay: 0.3)).0, .ok, "a standby that keeps up")
    }

    func testAWalClientThatReallyStopsReceivingIsStillCaught() {
        XCTAssertEqual(Analysis.assess(row("pg_receivewal", replayBytes: nil, write: 4_000)).0, .critical, "its WRITE lag in time is judged")
        XCTAssertEqual(Analysis.assess(row("pg_receivewal", replayBytes: nil, write: 2, writeBytes: 900_000_000)).0, .ok, "a burst of WAL makes it look megabytes behind for a moment: not an alarm")
        XCTAssertNotEqual(Analysis.assess(row("pg_receivewal", replayBytes: nil, state: "catchup")).0, .ok, "and a client that is not streaming")
    }

    func testTheReplicationScreenDoesNotCallItAStandbyProblem() {
        let status = Analysis.buildReplicationStatus(role: "primary", replicas: [row("pg_receivewal", replayBytes: nil)], slots: [], standby: nil)
        XCTAssertEqual(status.severity, .ok)
        XCTAssertEqual(status.replicas.first?.severity, .ok)
    }
}
