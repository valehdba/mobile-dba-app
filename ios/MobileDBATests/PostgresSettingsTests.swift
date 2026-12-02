import XCTest
@testable import MobileDBA

/// F33: reading a setting's value, deciding what was changed, and comparing two servers. Pure; the real `pg_settings` is in SettingsIntegrationTests.
final class PostgresSettingsTests: XCTestCase {
    private func setting(_ name: String, _ value: String?, unit: String? = nil, boot: String? = nil, source: String = "configuration file", type: String = "integer",
                         context: String = "sighup", pending: Bool = false, desc: String = "a setting") -> PGSetting {
        PGSetting(name: name, value: value, unit: unit, category: "Test", shortDescription: desc, extraDescription: nil, context: context, vartype: type, source: source,
                  minValue: nil, maxValue: nil, enumValues: [], bootValue: boot, sourceFile: nil, sourceLine: nil, pendingRestart: pending)
    }

    // MARK: values as postgresql.conf writes them

    func testValuesAreShownTheWayTheConfigurationFileWritesThem() {
        XCTAssertEqual(PGSettingFormat.display("16384", unit: "8kB"), "128MB")
        XCTAssertEqual(PGSettingFormat.display("131072", unit: "kB"), "128MB")
        XCTAssertEqual(PGSettingFormat.display("4194304", unit: "8kB"), "32GB")
        XCTAssertEqual(PGSettingFormat.display("1000", unit: "kB"), "1000kB")
        XCTAssertEqual(PGSettingFormat.display("300000", unit: "ms"), "5min")
        XCTAssertEqual(PGSettingFormat.display("1000", unit: "ms"), "1s")
        XCTAssertEqual(PGSettingFormat.display("1500", unit: "ms"), "1500ms")
        XCTAssertEqual(PGSettingFormat.display("60", unit: "s"), "1min")
        XCTAssertEqual(PGSettingFormat.display("0", unit: "ms"), "0")
        XCTAssertEqual(PGSettingFormat.display("0", unit: "8kB"), "0")
        XCTAssertEqual(PGSettingFormat.display("on", unit: nil), "on")
        XCTAssertEqual(PGSettingFormat.display("100", unit: nil), "100")
        XCTAssertEqual(PGSettingFormat.display("7", unit: "widgets"), "7 widgets", "a unit it does not know is shown as it is")
        XCTAssertEqual(PGSettingFormat.display("-1", unit: "ms"), "-1", "-1 means off: no unit to mislead")
    }

    func testTheSameValueInDifferentUnitsIsTheSameValue() {
        XCTAssertEqual(PGSettingFormat.canonical("16384", unit: "8kB", type: "integer"), PGSettingFormat.canonical("131072", unit: "kB", type: "integer"))
        XCTAssertEqual(PGSettingFormat.canonical("5", unit: "min", type: "integer"), PGSettingFormat.canonical("300000", unit: "ms", type: "integer"))
        XCTAssertNotEqual(PGSettingFormat.canonical("16384", unit: "8kB", type: "integer"), PGSettingFormat.canonical("16385", unit: "8kB", type: "integer"))
        for t in ["on", "true", "yes", "1", "ON"] { XCTAssertEqual(PGSettingFormat.canonical(t, unit: nil, type: "bool"), "on", t) }
        for f in ["off", "false", "no", "0"] { XCTAssertEqual(PGSettingFormat.canonical(f, unit: nil, type: "bool"), "off", f) }
        XCTAssertEqual(PGSettingFormat.canonical("1.0", unit: nil, type: "real"), PGSettingFormat.canonical("1", unit: nil, type: "real"))
        XCTAssertNotEqual(PGSettingFormat.canonical("mixed", unit: nil, type: "enum"), PGSettingFormat.canonical("Mixed", unit: nil, type: "enum"), "text is compared exactly")
    }

    // MARK: changed from the default

    func testChangedFromDefault() {
        XCTAssertTrue(setting("work_mem", "65536", unit: "kB", boot: "4096").changedFromDefault)
        XCTAssertFalse(setting("work_mem", "4096", unit: "kB", boot: "4096").changedFromDefault, "set, but to what it already was")
        XCTAssertFalse(setting("work_mem", "4096", unit: "kB", boot: "4096", source: "default").changedFromDefault)
        XCTAssertFalse(setting("wal_segment_size", "16777216", unit: "B", boot: "1", source: "override").changedFromDefault, "chosen by the server itself")
        XCTAssertFalse(setting("hidden_one", nil, boot: "1").changedFromDefault, "nothing visible to compare")
        XCTAssertTrue(setting("max_connections", "50", boot: "100", source: "command line").changedFromDefault)
        XCTAssertFalse(setting("shared_buffers", "16384", unit: "8kB", boot: "1024", source: "default").changedFromDefault)
        XCTAssertFalse(setting("shared_buffers", "16384", unit: "8kB", boot: "16384").changedFromDefault, "128MB spelled two ways is still the default")
    }

    func testSecretsAreRecognisedByName() {
        for n in ["primary_conninfo", "archive_command", "restore_command", "ssl_passphrase_command", "archive_cleanup_command", "recovery_end_command", "some_password_x"] {
            XCTAssertTrue(PGSettingFormat.isSensitive(n), n)
        }
        for n in ["work_mem", "archive_mode", "ssl_cert_file", "ssl", "primary_slot_name", "log_line_prefix", "shared_preload_libraries"] { XCTAssertFalse(PGSettingFormat.isSensitive(n), n) }
    }

    func testWhatItTakesToChangeIsSaidInWords() {
        XCTAssertEqual(setting("a", "1", context: "postmaster").contextExplanation, "Needs a restart of the server.")
        XCTAssertTrue(setting("a", "1", context: "sighup").contextExplanation.contains("reload"))
        XCTAssertTrue(setting("a", "1", context: "internal").contextExplanation.contains("cannot be changed"))
        XCTAssertTrue(setting("a", "1", context: "user").contextExplanation.contains("own session"))
    }

    // MARK: the list

    func testTheFiltersAndTheSearch() {
        let list = [setting("work_mem", "65536", unit: "kB", boot: "4096", desc: "Sets the maximum memory for query operations"),
                    setting("max_connections", "50", boot: "100", context: "postmaster", pending: true),
                    setting("fsync", "on", boot: "on", source: "default", type: "bool")]
        XCTAssertEqual(SettingsFilter.apply(list, .changed, query: "").map(\.name), ["max_connections", "work_mem"])
        XCTAssertEqual(SettingsFilter.apply(list, .pending, query: "").map(\.name), ["max_connections"])
        XCTAssertEqual(SettingsFilter.apply(list, .all, query: "").map(\.name), ["fsync", "max_connections", "work_mem"], "sorted by name")
        XCTAssertEqual(SettingsFilter.apply(list, .all, query: "WORK").map(\.name), ["work_mem"], "case does not matter")
        XCTAssertEqual(SettingsFilter.apply(list, .all, query: "query operations").map(\.name), ["work_mem"], "the description is searched too")
        XCTAssertTrue(SettingsFilter.apply(list, .changed, query: "fsync").isEmpty)
    }

    // MARK: the comparison

    func testTheSameValueWrittenDifferentlyIsNotADifference() {
        let a = [setting("shared_buffers", "16384", unit: "8kB", boot: "1024")]
        let b = [setting("shared_buffers", "131072", unit: "kB", boot: "8192")]
        let d = SettingsDiff.compare(a, b, onlyChanged: false)
        XCTAssertTrue(d.rows.isEmpty); XCTAssertEqual(d.same, 1)
    }

    func testDifferencesAndSettingsThatExistOnOneSideOnly() {
        let a = [setting("work_mem", "4096", unit: "kB", boot: "4096", source: "default"), setting("max_connections", "100", boot: "100", source: "default"),
                 setting("old_only", "x", boot: "y", type: "string")]
        let b = [setting("work_mem", "65536", unit: "kB", boot: "4096"), setting("max_connections", "100", boot: "100", source: "default"),
                 setting("new_only", "x", boot: "y", type: "string")]
        let d = SettingsDiff.compare(a, b)
        XCTAssertEqual(d.different.map(\.name), ["work_mem"])
        XCTAssertEqual(d.different.first?.a?.display, "4MB"); XCTAssertEqual(d.different.first?.b?.display, "64MB")
        XCTAssertEqual(d.onlyA.map(\.name), ["old_only"]); XCTAssertEqual(d.onlyB.map(\.name), ["new_only"])
        XCTAssertEqual(d.same, 1)
    }

    func testOnlyChangedHidesTheNoiseOfTwoVersionsDefaults() {
        // the defaults of two PostgreSQL versions differ; that is not drift
        let a = [setting("wal_compression", "off", boot: "off", source: "default", type: "bool"), setting("only_in_old", "1", boot: "1", source: "default")]
        let b = [setting("wal_compression", "lz4", boot: "lz4", source: "default", type: "enum"), setting("only_in_new", "1", boot: "1", source: "default")]
        let quiet = SettingsDiff.compare(a, b, onlyChanged: true)
        XCTAssertTrue(quiet.rows.isEmpty, "all at their defaults on both sides")
        XCTAssertEqual(quiet.notChangedEither, 3)
        XCTAssertEqual(SettingsDiff.compare(a, b, onlyChanged: false).rows.count, 3, "with the filter off everything is listed")
    }

    func testSecretsAndDifferencesByDesignAreLeftOutAndCounted() {
        let a = [setting("archive_command", "cp a b", boot: "", type: "string"), setting("port", "5432", boot: "5432"), setting("data_directory", "/a", boot: "", type: "string"),
                 setting("work_mem", "1", boot: "2")]
        let b = [setting("archive_command", "cp c d", boot: "", type: "string"), setting("port", "5433", boot: "5432"), setting("data_directory", "/b", boot: "", type: "string"),
                 setting("work_mem", "3", boot: "2")]
        let d = SettingsDiff.compare(a, b)
        XCTAssertEqual(d.different.map(\.name), ["work_mem"])
        XCTAssertEqual(d.hiddenSensitive, 1); XCTAssertEqual(d.hostSpecific, 2)
        XCTAssertFalse(d.rows.contains { $0.name == "archive_command" }, "a command is never put on the screen by a comparison")
        let withHost = SettingsDiff.compare(a, b, includeHostSpecific: true)
        XCTAssertEqual(Set(withHost.different.map(\.name)), ["work_mem", "port", "data_directory"])
        XCTAssertEqual(withHost.hiddenSensitive, 1, "secrets stay out whatever the switches say")
    }

    func testASettingNotVisibleOnOneSideIsNotCalledADifference() {
        let d = SettingsDiff.compare([setting("x", nil, boot: "1")], [setting("x", "2", boot: "1")], onlyChanged: false)
        XCTAssertTrue(d.rows.isEmpty); XCTAssertEqual(d.same, 0)
    }
}
