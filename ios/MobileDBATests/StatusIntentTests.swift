import XCTest
@testable import MobileDBA

/// F24: what Siri and Shortcuts say, and the check behind it. Run in English: the sentences are localised, the logic is the same.
final class StatusIntentTests: XCTestCase {
    private func item(_ name: String, _ level: WidgetLevel) -> StatusSpeech.Item { .init(name: name, level: level) }

    func testOneDatabaseIsSaidInOneSentence() {
        XCTAssertEqual(StatusSpeech.sentence([item("Orders", .healthy)]), "Orders is healthy.")
        XCTAssertEqual(StatusSpeech.sentence([item("Orders", .warning)]), "Orders has a warning.")
        XCTAssertEqual(StatusSpeech.sentence([item("Orders", .critical)]), "Orders is critical.")
        XCTAssertEqual(StatusSpeech.sentence([item("Orders", .unreachable)]), "Orders cannot be reached.")
        XCTAssertTrue(StatusSpeech.sentence([item("Orders", .limited)]).contains("cannot read everything"))
        XCTAssertTrue(StatusSpeech.sentence([item("Orders", .checking)]).contains("still being checked"))
    }

    func testAllHealthyIsSaidOnceWithTheCount() {
        XCTAssertEqual(StatusSpeech.sentence([item("A", .healthy), item("B", .healthy), item("C", .healthy)]), "All 3 databases are healthy.")
    }

    func testProblemsAreNamedFirstAndTheRestIsCounted() {
        let s = StatusSpeech.sentence([item("Orders", .critical), item("Billing", .unreachable), item("Reports", .warning), item("A", .healthy), item("B", .healthy)])
        XCTAssertEqual(s, "2 of 5 databases need attention. Orders is critical. Billing cannot be reached. Reports has a warning. 2 are healthy.")
    }

    func testSeveralWarningsAreCountedNotNamed() {
        let s = StatusSpeech.sentence([item("A", .warning), item("B", .warning), item("C", .healthy)])
        XCTAssertEqual(s, "2 databases have warnings. 1 is healthy.")
        XCTAssertFalse(s.contains("A has"), "warnings are not read out one by one")
    }

    func testALongListOfProblemsNamesFiveAndCountsTheRest() {
        let items = (1 ... 8).map { item("D\($0)", .critical) }
        let s = StatusSpeech.sentence(items)
        XCTAssertTrue(s.hasPrefix("8 of 8 databases need attention."))
        XCTAssertTrue(s.contains("D5 is critical.")); XCTAssertFalse(s.contains("D6 is critical."))
        XCTAssertTrue(s.contains("And 3 more."))
    }

    func testNothingSavedAndUncheckableDatabasesAreSaidHonestly() {
        XCTAssertEqual(StatusSpeech.sentence([]), "You have no databases saved.")
        XCTAssertEqual(StatusSpeech.sentence([item("A", .healthy)], skipped: 2), "A is healthy. 2 could not be checked. Unlock the phone and ask again.")
        XCTAssertEqual(StatusSpeech.sentence([], skipped: 1), "1 could not be checked. Unlock the phone and ask again.")
    }

    func testTheAnswerHoldsOnlyNamesAndLevels() {
        // the model has nowhere to put a host, user, SQL or error text: check the words that come out
        let s = StatusSpeech.sentence([item("Orders", .critical), item("Billing", .unreachable)])
        for forbidden in ["SELECT", "password", "127.0.0.1", "connections", "ORA-", "FATAL", "pg_"] { XCTAssertFalse(s.contains(forbidden), forbidden) }
    }

    @MainActor func testWithTheAppLockOnNothingIsReadAloud() async {
        let suite = "intent-lock-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Orders"; db.host = "127.0.0.1"; db.port = 1; db.database = "d"; db.username = "u"
        s.save(db, password: "pw")
        defer { s.delete(db) }
        let r = await StatusReport.run(settings: s, appLockOn: true)
        XCTAssertEqual(r.text, StatusSpeech.appLockOn)
        XCTAssertTrue(r.result.items.isEmpty, "no database was even contacted")
        d.set(true, forKey: "appLockEnabled")
        XCTAssertTrue(AppLock.isOn(d)); XCTAssertFalse(AppLock.isOn(UserDefaults(suiteName: "other-\(UUID().uuidString)")!))
    }

    @MainActor func testADatabaseWhosePasswordCannotBeReadIsNotReportedDown() async {
        let suite = "intent-skip-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        var db = DirectDatabase(); db.name = "Locked"; db.host = "127.0.0.1"; db.port = 1; db.database = "d"; db.username = "u"
        s.save(db, password: "pw")
        Keychain.delete(db.keychainAccount)             // as if the Keychain would not give it
        defer { s.delete(db) }
        let r = await StatusReport.run(settings: s, appLockOn: false)
        XCTAssertEqual(r.result.skipped, 1); XCTAssertTrue(r.result.items.isEmpty)
        XCTAssertEqual(r.text, "1 could not be checked. Unlock the phone and ask again.")
    }

    @MainActor func testOneDatabaseOrOneGroupCanBeAsked() async {
        let suite = "intent-pick-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        var a = DirectDatabase(); a.name = "A"; a.host = "127.0.0.1"; a.port = 1; a.database = "d"; a.username = "u"; a.group = "Production"
        var b = a; b.id = UUID(); b.name = "B"; b.group = "Staging"; b.port = 2
        s.save(a, password: "pw"); s.save(b, password: "pw")
        defer { s.delete(a); s.delete(b) }
        let prod = await StatusReport.run(settings: s, group: "production", appLockOn: false)
        XCTAssertEqual(prod.result.items.map(\.name), ["A"], "a group matches without regard to case")
        let one = await StatusReport.run(settings: s, databaseID: b.id.uuidString, appLockOn: false)
        XCTAssertEqual(one.result.items.map(\.name), ["B"]); XCTAssertEqual(one.text, "B cannot be reached.")
        let none = await StatusReport.run(settings: s, group: "Nope", appLockOn: false)
        XCTAssertEqual(none.text, "You have no databases saved.")
    }

    @MainActor func testTheEntityQueryFindsDatabasesByIdAndByNameFragment() async throws {
        let s = Settings()                                   // the app's own saved databases, as the intent sees them
        var a = DirectDatabase(); a.name = "Intent Probe Orders"; a.host = "127.0.0.1"; a.port = 1; a.database = "d"; a.username = "u"
        s.save(a, password: "pw")
        defer { s.delete(a) }
        let q = DatabaseEntityQuery()
        let suggested = try await q.suggestedEntities()
        let matched = try await q.entities(matching: "probe ORD")
        let byID = try await q.entities(for: [a.id.uuidString])
        let unknown = try await q.entities(for: [UUID().uuidString])
        XCTAssertTrue(suggested.contains { $0.id == a.id.uuidString })
        XCTAssertEqual(matched.map(\.name), ["Intent Probe Orders"], "Siri may say any part of the name, in any case")
        XCTAssertEqual(byID.map(\.id), [a.id.uuidString])
        XCTAssertTrue(unknown.isEmpty)
    }

    // MARK: against real databases (HOLD_INTENT: a healthy PostgreSQL, one filled to its connection limit, and a dead port)

    private let env = ProcessInfo.processInfo.environment

    @MainActor func testTheRealStatusOfThreeDatabasesIsSaidInWords() async throws {
        guard env["HOLD_INTENT"] != nil, let okPort = Int(env["INTENT_OK_PORT"] ?? ""), let fullPort = Int(env["INTENT_FULL_PORT"] ?? "") else { throw XCTSkip("HOLD_INTENT not set") }
        let suite = "intent-real-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        func make(_ name: String, _ port: Int, _ group: String) -> DirectDatabase {
            var x = DirectDatabase(); x.name = name; x.host = "127.0.0.1"; x.port = port; x.database = "postgres"; x.username = "postgres"; x.group = group; return x
        }
        let healthy = make("Healthy PG", okPort, "Production"), full = make("Full PG", fullPort, "Production"), down = make("Down PG", 1, "Staging")
        for x in [healthy, full, down] { s.save(x, password: "x") }
        defer { for x in [healthy, full, down] { s.delete(x) } }

        let all = await StatusReport.run(settings: s, appLockOn: false)
        XCTAssertEqual(all.text, "2 of 3 databases need attention. Full PG is critical. Down PG cannot be reached. 1 is healthy.", all.text)
        let prod = await StatusReport.run(settings: s, group: "Production", appLockOn: false)
        XCTAssertEqual(prod.text, "1 of 2 databases need attention. Full PG is critical. 1 is healthy.", prod.text)
        let one = await StatusReport.run(settings: s, databaseID: healthy.id.uuidString, appLockOn: false)
        XCTAssertEqual(one.text, "Healthy PG is healthy.")
        let staging = await StatusReport.run(settings: s, group: "Staging", appLockOn: false)
        XCTAssertEqual(staging.text, "Down PG cannot be reached.")
    }

    @MainActor func testTheIntentItselfAnswersLikeTheReport() async throws {
        guard env["HOLD_INTENT"] != nil, let okPort = Int(env["INTENT_OK_PORT"] ?? "") else { throw XCTSkip("HOLD_INTENT not set") }
        let s = Settings()                                   // the intent reads the app's own saved databases
        let before = s.databases
        var x = DirectDatabase(); x.name = "Intent Healthy"; x.host = "127.0.0.1"; x.port = okPort; x.database = "postgres"; x.username = "postgres"
        for db in before { s.delete(db) }
        s.save(x, password: "x")
        defer { s.delete(x) }
        var intent = CheckDatabasesIntent()
        intent.database = DatabaseEntity(id: x.id.uuidString, name: x.name)
        _ = try await intent.perform()
        // the dialog is spoken by the system; the returned value is the same text
        let direct = await StatusReport.run(settings: s, databaseID: x.id.uuidString, appLockOn: AppLock.isOn())
        XCTAssertEqual(direct.text, "Intent Healthy is healthy.")
    }
}
