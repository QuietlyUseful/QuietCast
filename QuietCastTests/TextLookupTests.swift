import Foundation
import Testing
@testable import QuietCastCore

/// The text-lookup port (docs/android/shared-code.md §3). On Android, Core's
/// strings come from `StringTable` reading the String Catalog itself; on iOS
/// from Foundation, through the compiled bundle. These hold the first to the
/// second: if they agree here, a German listener reads the same words on both.
@Suite("The text-lookup port")
struct TextLookupTests {

    // MARK: - Agreement with Apple's lookup

    #if canImport(Darwin)
    private static var source: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "QuietCastCore/Localizable.xcstrings")
    }

    /// The specifiers a key's call site passes, in order: `%lld` or `%@`.
    private static func kinds(in key: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #"%%|%(lld|@)"#)
        return pattern.matches(in: key, range: NSRange(key.startIndex..., in: key)).compactMap {
            Range($0.range(at: 1), in: key).map { String(key[$0]) }
        }
    }

    /// What Foundation answers for `key` in `language`: the format from the
    /// compiled bundle, plural rules and all, formatted for that locale, as
    /// `String(localized:)` does. (Building a `String.LocalizationValue` by
    /// hand here instead made the compiler use 8.5 GB and be killed.)
    private static func foundation(key: String, kinds: [String], count: Int64, language: String) throws -> ([StringTable.Argument], String) {
        let path = try #require(CoreStrings.bundle.path(forResource: language, ofType: "lproj"), "\(language)")
        let bundle = try #require(Bundle(path: path))
        var arguments: [StringTable.Argument] = []
        var native: [any CVarArg] = []
        for (index, kind) in kinds.enumerated() {
            if kind == "lld" {
                let number = index == kinds.firstIndex(of: "lld") ? count : count + 7
                arguments.append(.integer(number))
                native.append(number)
            } else {
                let text = "‹\(index + 1)›"
                arguments.append(.text(text))
                native.append(text)
            }
        }
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        return (arguments, String(format: format, locale: Locale(identifier: language), arguments: native))
    }

    /// Counts that between them reach every plural form in every language
    /// QuietCast ships, and the forms of languages it does not
    /// (Arabic's six), which the rule still knows.
    private static let counts: [Int64] = [0, 1, 2, 3, 5, 11, 21, 99, 100, 101, 102, 111, 1_000, 12_345, 1_000_000]

    @Test("Every Core string, in every language, at every plural form, reads as Foundation reads it")
    func agreesWithFoundation() throws {
        let catalogue = try String(contentsOf: Self.source, encoding: .utf8)
        let table = StringTable(catalogue: catalogue)
        let keys = try #require(
            (try JSONSerialization.jsonObject(with: Data(catalogue.utf8)) as? [String: Any])?["strings"] as? [String: Any]
        ).keys.sorted()
        // Not `en-US`: the `locale:` path opens one language's folder alone,
        // and `en-US` holds only its American spellings, so through it every
        // English plural reads "1 albums". A phone set to US English falls
        // back to `en` key by key and does not (measured 2026-10-16, on a
        // simulator set to `en-US`); `americanEnglish` checks the table does
        // the same.
        let languages = CoreStrings.bundle.localizations.filter { $0 != "Base" && $0 != "en-US" }

        var compared = 0
        for language in languages {
            for key in keys {
                let kinds = Self.kinds(in: key)
                for count in kinds.contains("lld") ? Self.counts : [0] {
                    let (arguments, expected) = try Self.foundation(key: key, kinds: kinds, count: count, language: language)
                    let actual = table.text(key, arguments: arguments, language: language)
                    #expect(actual == expected, "\(language), \(count): \(key)")
                    compared += 1
                }
            }
        }
        // English and the seven translations: Arabic went on 2026-12-26.
        #expect(languages.count == 8, "the compiled bundle has \(languages)")
        #expect(compared > 2_500, "compared only \(compared): the catalogue was not read")
    }
    #endif

    // MARK: - The parts

    @Test("Arabic's six plural forms fall where CLDR puts them")
    func arabicPlurals() {
        let expected: [(Int64, String)] = [
            (0, "zero"), (1, "one"), (2, "two"), (3, "few"), (10, "few"), (11, "many"),
            (99, "many"), (100, "other"), (102, "other"), (103, "few"), (111, "many"),
        ]
        for (n, form) in expected {
            #expect(PluralRule.category(for: n, language: "ar") == form, "\(n)")
        }
        #expect(PluralRule.category(for: 0, language: "fr") == "one")
        #expect(PluralRule.category(for: 0, language: "de") == "other")
        #expect(PluralRule.category(for: 1, language: "pt-BR") == "one")
    }

    @Test("Numbered specifiers read their own argument, and a percent sign is a percent sign")
    func formatting() {
        let arguments: [StringTable.Argument] = [.integer(3), .text("Jazz")]
        #expect(StringTable.format("%lld tracks · %@", arguments) == "3 tracks · Jazz")
        #expect(StringTable.format("%2$@ · %1$lld", arguments) == "Jazz · 3")
        #expect(StringTable.format("100%% · %@", [.text("x")]) == "100% · x")
        #expect(StringTable.format("%2$@", arguments) == "Jazz", "a form that drops the count")
    }

    @Test("A reader gets their language, its nearest relative, or English")
    func languageChoice() {
        let available = ["ar", "de", "en", "en-US", "pt-BR", "tr"]
        #expect(StringTable.language(for: ["de-AT"], available: available) == "de")
        #expect(StringTable.language(for: ["pt-PT"], available: available) == "pt-BR")
        #expect(StringTable.language(for: ["en-US"], available: available) == "en-US")
        #expect(StringTable.language(for: ["ja", "tr"], available: available) == "tr")
        #expect(StringTable.language(for: ["ja"], available: available) == "en")
    }

    /// As a phone set to US English reads Core (measured on a simulator):
    /// American spellings where `en-US` has them, English plurals otherwise.
    @Test("US English takes its own spellings and English's plurals")
    func americanEnglish() throws {
        #if canImport(Darwin)
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "QuietCastCore/Localizable.xcstrings")
        let table = StringTable(catalogue: try String(contentsOf: url, encoding: .utf8))
        #else
        let table = StringTable.core
        #endif
        #expect(table.text("Favourites", arguments: [], language: "en-US") == "Favorites")
        #expect(table.text("%lld albums", arguments: [.integer(1)], language: "en-US") == "1 album")
        #expect(table.text("%lld albums", arguments: [.integer(3)], language: "en-US") == "3 albums")
        #expect(table.text("Favourites", arguments: [], language: "en") == "Favourites")
    }

    @Test("Numbers are grouped as each language groups them")
    func grouping() {
        #expect(StringTable.grouped(1_000_000, language: "en") == "1,000,000")
        #expect(StringTable.grouped(1_000_000, language: "de") == "1.000.000")
        let narrowSpace = "\u{202F}"
        #expect(StringTable.grouped(1_000_000, language: "fr") == ["1", "000", "000"].joined(separator: narrowSpace))
        #expect(StringTable.grouped(1_000, language: "es") == "1000")
        #expect(StringTable.grouped(12_345, language: "es") == "12.345")
        #expect(StringTable.grouped(1_000, language: "it") == "1000")
        #expect(StringTable.grouped(999, language: "en") == "999")
    }

    @Test("A key with no translation reads as its English, formatted")
    func missing() {
        let table = StringTable(languages: ["de": ["Hello": .text("Hallo")]])
        #expect(table.text("Hello", arguments: [], language: "de") == "Hallo")
        #expect(table.text("%lld new", arguments: [.integer(4)], language: "de") == "4 new")
        // A translation still to come: English's plural, not the bare key.
        let partial = StringTable(languages: [
            "en": ["%lld albums": .plural(["one": "%lld album", "other": "%lld albums"])],
            "de": [:],
        ])
        #expect(partial.text("%lld albums", arguments: [.integer(1)], language: "de") == "1 album")
    }

    /// The one string the Android build used to fail on (it had no table).
    @Test("Core's own lookup answers in the language asked for")
    func coreLookup() {
        let german = CoreStrings.text("This connection isn't encrypted", locale: Locale(identifier: "de"))
        #expect(german != "This connection isn't encrypted")
        #expect(!german.isEmpty)
        #expect(CoreStrings.text("This connection isn't encrypted", locale: Locale(identifier: "en")) == "This connection isn't encrypted")
    }
}
