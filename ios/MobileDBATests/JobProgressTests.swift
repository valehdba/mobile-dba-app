import XCTest
@testable import MobileDBA

/// F20: what a progress bar says, and when a time left is shown. The queries are checked against a real server in DirectIntegrationTests.
final class JobProgressTests: XCTestCase {
    private func job(done: Int64? = nil, total: Int64? = nil, unit: String? = "blocks", elapsed: Double? = 100, remaining: Double? = nil, step: Bool = false) -> JobProgress {
        JobProgress(id: "x", kind: "VACUUM", object: "public.t", user: "u", database: "d", phase: "scanning heap", done: done, total: total, unit: unit,
                    elapsedSeconds: elapsed, remainingSeconds: remaining, stepOnly: step, session: "pid 1")
    }

    func testFractionIsOnlyKnownWithATotalAndStaysBetweenZeroAndOne() {
        XCTAssertEqual(job(done: 25, total: 100).fraction, 0.25)
        XCTAssertEqual(job(done: 0, total: 100).fraction, 0)
        XCTAssertNil(job(done: 25, total: nil).fraction, "no total (a COPY from a pipe): no percentage")
        XCTAssertNil(job(done: 25, total: 0).fraction)
        XCTAssertNil(job(done: nil, total: 100).fraction)
        XCTAssertEqual(job(done: 150, total: 100).fraction, 1, "a total that was an estimate and was passed")
        XCTAssertEqual(job(done: -5, total: 100).fraction, 0)
    }

    func testQuantityReadsInPlainWords() {
        XCTAssertEqual(job(done: 1_234, total: 98_765).quantity, "\(Int64(1_234).formatted()) of \(Int64(98_765).formatted()) blocks", "numbers follow the phone's locale")
        XCTAssertEqual(job(done: 1_234, total: nil, unit: "rows").quantity, "\(Int64(1_234).formatted()) rows")
        XCTAssertEqual(job(done: 3 * 1_048_576, total: 10 * 1_048_576, unit: "bytes").quantity, "\(Tablespaces.format(3 * 1_048_576)) of \(Tablespaces.format(10 * 1_048_576))")
        XCTAssertNil(job(done: nil, total: 100).quantity)
        XCTAssertEqual(job(done: 5, total: 10, unit: nil).quantity, "5 of 10")
    }

    func testTimeLeftIsOnlyEstimatedWhenItCanBeTrusted() {
        XCTAssertEqual(JobProgress.estimate(elapsed: 100, fraction: 0.5)!, 100, accuracy: 0.001, "half done after 100 s: 100 s left")
        XCTAssertEqual(JobProgress.estimate(elapsed: 60, fraction: 0.25)!, 180, accuracy: 0.001)
        XCTAssertNil(JobProgress.estimate(elapsed: 5, fraction: 0.5), "too little history")
        XCTAssertNil(JobProgress.estimate(elapsed: 100, fraction: 0.01), "too little done")
        XCTAssertNil(JobProgress.estimate(elapsed: 100, fraction: 1), "finished")
        XCTAssertNil(JobProgress.estimate(elapsed: 100, fraction: nil))
        XCTAssertNil(JobProgress.estimate(elapsed: nil, fraction: 0.5))
    }

    func testTheOldestJobIsFirst() {
        let a = job(elapsed: 10), b = job(elapsed: 500), c = job(elapsed: nil)
        XCTAssertEqual(JobProgress.ranked([a, b, c]).map(\.elapsedSeconds), [500, 10, nil])
    }

    func testOracleOperationsKeepTheirOwnTimeEstimate() {
        let op = LongOperation(id: "12,345", user: "HR", operation: "Table Scan", target: "HR.EMP", done: 50, total: 200, units: "Blocks",
                               remainingSeconds: 90, elapsedSeconds: 30, message: "Table Scan: HR.EMP: 50 out of 200 Blocks done")
        let j = JobProgress.from(op)
        XCTAssertEqual(j.kind, "Table Scan"); XCTAssertEqual(j.object, "HR.EMP"); XCTAssertEqual(j.fraction, 0.25)
        XCTAssertEqual(j.remainingSeconds, 90); XCTAssertFalse(j.stepOnly); XCTAssertEqual(j.session, "session 12,345")
        XCTAssertNil(JobProgress.from(LongOperation(id: "1,1", user: nil, operation: "x", target: nil, done: 1, total: 2, units: nil,
                                                    remainingSeconds: 0, elapsedSeconds: 1, message: nil)).remainingSeconds, "0 means unknown to Oracle")
    }

    func testTheQueryOnlyReadsTheProgressViews() {
        let sql = PostgresDirect.progressSQL.lowercased()
        for v in ["vacuum", "analyze", "cluster", "create_index", "basebackup", "copy"] { XCTAssertTrue(sql.contains("pg_stat_progress_\(v)"), v) }
        for bad in ["insert ", "update ", "delete ", "drop ", "alter ", "create table", "pg_terminate", "pg_cancel"] { XCTAssertFalse(sql.contains(bad), bad) }
    }

    func testTheToolIsOfferedForBothDatabaseKinds() {
        XCTAssertTrue(DatabaseTool.available(for: .postgres).contains(.progress))
        XCTAssertTrue(DatabaseTool.available(for: .oracle).contains(.progress))
    }
}
