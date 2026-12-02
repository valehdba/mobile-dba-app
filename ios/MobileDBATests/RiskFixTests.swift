import XCTest
@testable import MobileDBA

/// F38: when an invalid index or an inactive slot may be dropped, what is said, and what is refused. Pure; the real server is in RiskFixIntegrationTests.
final class RiskFixTests: XCTestCase {
    private func index(valid: Bool = false, ready: Bool = false, primary: Bool = false, backs: Bool = false, building: Bool = false, can: Bool = true, owner: String = "app") -> IndexFixState {
        IndexFixState(schema: "public", name: "orders_ref_idx", table: "orders", definition: "CREATE UNIQUE INDEX orders_ref_idx ON public.orders USING btree (ref)",
                      valid: valid, ready: ready, primary: primary, backsConstraint: backs, building: building, owner: owner, canDrop: can)
    }
    private func slot(active: Bool = false, pid: Int? = nil, type: String = "physical", wal: String? = "reserved", bytes: Int64? = 3 << 30, name: String = "old_standby") -> SlotFixState {
        SlotFixState(name: name, type: type, active: active, activePid: pid, database: nil, walStatus: wal, retainedBytes: bytes)
    }
    private let dropIdx = RiskFix.dropInvalidIndex(schema: "public", index: "orders_ref_idx")
    private func plan(_ f: RiskFix, _ s: RiskFixState?) -> RiskFixPlan? { if case let .success(p) = RiskFixes.plan(f, state: s) { return p }; return nil }
    private func refusal(_ f: RiskFix, _ s: RiskFixState?) -> String? { if case let .failure(.why(w)) = RiskFixes.plan(f, state: s) { return w }; return nil }

    // MARK: the index

    func testABrokenIndexIsDroppedWithOneExactStatementAndItsDefinitionIsKept() throws {
        let p = try XCTUnwrap(plan(dropIdx, .index(index())))
        XCTAssertEqual(p.statement, "DROP INDEX CONCURRENTLY \"public\".\"orders_ref_idx\"")
        XCTAssertEqual(p.confirmWord, "orders_ref_idx"); XCTAssertFalse(p.needsAcknowledgement)
        XCTAssertEqual(p.definition, "CREATE UNIQUE INDEX orders_ref_idx ON public.orders USING btree (ref)")
        XCTAssertEqual(p.title, "Drop invalid index public.orders_ref_idx")
        XCTAssertTrue(p.warnings.contains { $0.contains("cannot be undone") && $0.contains("planner already ignores") })
        XCTAssertTrue(p.warnings.contains { $0.contains("CREATE INDEX CONCURRENTLY") && $0.contains("duplicate rows") })
        XCTAssertTrue(p.warnings.contains { $0.contains("not ready") }, "an interrupted build says so")
        XCTAssertFalse(try XCTUnwrap(plan(dropIdx, .index(index(ready: true)))).warnings.contains { $0.contains("not ready") })
    }

    func testAnIndexIsRefusedWhenItIsNotReallyBroken() {
        XCTAssertTrue(refusal(dropIdx, nil)?.contains("not found") == true)
        XCTAssertTrue(refusal(dropIdx, .slot(slot()))?.contains("not found") == true, "the wrong kind of object")
        XCTAssertTrue(refusal(dropIdx, .index(index(valid: true, ready: true)))?.contains("is valid") == true)
        XCTAssertTrue(refusal(dropIdx, .index(index(building: true)))?.contains("being built right now") == true, "invalid only until the build finishes")
        XCTAssertTrue(refusal(dropIdx, .index(index(primary: true)))?.contains("primary key") == true)
        XCTAssertTrue(refusal(dropIdx, .index(index(backs: true)))?.contains("backs a constraint") == true)
        let notMine = refusal(dropIdx, .index(index(can: false, owner: "boss")))
        XCTAssertTrue(notMine?.contains("belongs to boss") == true, notMine ?? "nil")
        XCTAssertNotNil(plan(dropIdx, .index(index(valid: true, ready: false))), "valid but not ready is still broken")
    }

    func testAnAwkwardIndexNameStaysInsideItsQuotes() throws {
        var x = index(); x = IndexFixState(schema: "my \"s\"", name: "we\"ird'; DROP TABLE t;--", table: "t", definition: "d", valid: false, ready: false, primary: false, backsConstraint: false, building: false, owner: "a", canDrop: true)
        let p = try XCTUnwrap(plan(.dropInvalidIndex(schema: x.schema, index: x.name), .index(x)))
        XCTAssertEqual(p.statement, "DROP INDEX CONCURRENTLY \"my \"\"s\"\"\".\"we\"\"ird'; DROP TABLE t;--\"")
    }

    // MARK: the slot

    func testAnInactiveSlotNeedsOneMoreConfirmationAndSaysWhatItFrees() throws {
        let p = try XCTUnwrap(plan(.dropSlot(name: "old_standby"), .slot(slot())))
        XCTAssertEqual(p.statement, "SELECT pg_drop_replication_slot('old_standby')")
        XCTAssertTrue(p.needsAcknowledgement); XCTAssertEqual(p.acknowledgement, "I know nothing needs this slot any more.")
        XCTAssertEqual(p.confirmWord, "old_standby")
        XCTAssertTrue(p.warnings.contains { $0.contains("cannot be undone") && $0.contains("rebuilt or synchronised") })
        XCTAssertTrue(p.warnings.contains { $0.contains("frees about 3.0 GiB of WAL") }, p.warnings.joined(separator: "\n"))
        XCTAssertNil(p.definition)
    }

    func testASlotInUseIsNeverDropped() {
        let w = refusal(.dropSlot(name: "live"), .slot(slot(active: true, pid: 4711, name: "live")))
        XCTAssertTrue(w?.contains("in use right now (process 4711)") == true, w ?? "nil")
        XCTAssertTrue(refusal(.dropSlot(name: "gone"), nil)?.contains("not found") == true)
        XCTAssertTrue(refusal(.dropSlot(name: "x"), .index(index()))?.contains("not found") == true)
    }

    func testLogicalAndLostSlotsGetTheirOwnWarnings() throws {
        let logical = try XCTUnwrap(plan(.dropSlot(name: "sub1"), .slot(slot(type: "logical", name: "sub1")))).warnings
        XCTAssertTrue(logical.contains { $0.contains("subscription") && $0.contains("drop or disable the subscription there first") })
        let lost = try XCTUnwrap(plan(.dropSlot(name: "dead"), .slot(slot(wal: "lost", bytes: nil, name: "dead")))).warnings
        XCTAssertTrue(lost.contains { $0.contains("already lost") })
        XCTAssertFalse(lost.contains { $0.contains("frees about") })
    }

    func testAnAwkwardSlotNameIsAStringLiteralNotCode() throws {
        let p = try XCTUnwrap(plan(.dropSlot(name: "o'brien\\x"), .slot(slot(name: "o'brien\\x"))))
        XCTAssertEqual(p.statement, "SELECT pg_drop_replication_slot(E'o''brien\\\\x')")
    }

    func testTheResultIsGoodOnlyWhenItIsReallyGone() {
        XCTAssertTrue(RiskFixes.verified(dropIdx, after: nil))
        XCTAssertFalse(RiskFixes.verified(dropIdx, after: .index(index())))
    }
}
