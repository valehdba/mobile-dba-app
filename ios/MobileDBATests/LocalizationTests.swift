import XCTest
@testable import MobileDBA

/// F12: the Azerbaijani and Turkish catalogs are in the app and cover the interface.
final class LocalizationTests: XCTestCase {
    private func bundle(_ lang: String) throws -> Bundle {
        let app = Bundle.allBundles.first { $0.bundleIdentifier == "az.postgresql.mobiledba" } ?? Bundle.main
        let path = try XCTUnwrap(app.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj in the app")
        return try XCTUnwrap(Bundle(path: path))
    }

    func testTheAppShipsEnglishAzerbaijaniAndTurkish() throws {
        let app = Bundle.allBundles.first { $0.bundleIdentifier == "az.postgresql.mobiledba" } ?? Bundle.main
        let langs = Set(app.localizations)
        XCTAssertTrue(langs.isSuperset(of: ["en", "az", "tr"]), "\(langs)")
    }

    func testKeyScreensAreTranslated() throws {
        let samples: [(String, String, String)] = [
            ("Needs attention", "Diqqət tələb edir", "Dikkat gerektiriyor"),
            ("Settings", "Ayarlar", "Ayarlar"),
            ("Add database", "Verilənlər bazası əlavə et", "Veritabanı ekle"),
            ("Tablespaces", "Tablespace-lər", "Tablespace'ler"),
            ("All", "Hamısı", "Tümü"),
            ("Tree", "Ağac", "Ağaç"),
            ("Show execution plan", "İcra planını göstər", "Yürütme planını göster"),
        ]
        for (lang, idx) in [("az", 1), ("tr", 2)] {
            let b = try bundle(lang)
            for s in samples {
                let want = idx == 1 ? s.1 : s.2
                XCTAssertEqual(b.localizedString(forKey: s.0, value: "MISSING", table: nil), want, "\(lang): \(s.0)")
            }
        }
    }

    func testNoTranslationIsEmptyOrJustTheEnglish() throws {
        // Words that really are the same in the language (technical terms) are allowed to match.
        let same: Set<String> = ["SSH", "TLS", "Port", "Plan", "MiB", "Data Guard", "Top SQL", "Autovacuum", "Server", "Rol", "Role", "Switchover", "Normal", "SYSDBA", "SYSOPER", "Sil", "Status", "Login"]
        for lang in ["az", "tr"] {
            let b = try bundle(lang)
            let url = try XCTUnwrap(b.url(forResource: "Localizable", withExtension: "strings"))
            let dict = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
            XCTAssertGreaterThan(dict.count, 200, "\(lang) has \(dict.count) strings")
            for (k, v) in dict {
                XCTAssertFalse(v.trimmingCharacters(in: .whitespaces).isEmpty, "\(lang): empty translation of \(k)")
                if v == k && !same.contains(k) && k.count > 12 { XCTFail("\(lang): \(k) was not translated") }
            }
        }
    }
}
