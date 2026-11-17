import Foundation

/// Core's String Catalog as data, and what `String(localized:)` does with it:
/// the text-lookup port's adapter where Foundation has no catalogue lookup
/// (Android). Written for every platform, so the iOS suite can hold it to
/// Apple's own lookup, key by key and language by language
/// (`StringTableTests`).
///
/// On Android the table is `QuietCastCore/Localizable.xcstrings` itself,
/// embedded by `tools/l10n/android_table.py`; nothing is translated twice.
public struct StringTable: Sendable {
    /// One language's text for one key: a plain string, or one per plural
    /// form (`zero`, `one`, `two`, `few`, `many`, `other`).
    public enum Entry: Sendable, Equatable {
        case text(String)
        case plural([String: String])

    }

    /// An interpolated value, as it was rendered for the format.
    public enum Argument: Sendable, Equatable {
        case integer(Int64)
        case text(String)

        /// As Foundation renders it in a localised string: a number grouped
        /// as the language groups it, and text wrapped in directional
        /// isolates (U+2068 … U+2069) when the sentence around it is
        /// right-to-left, so a Latin name inside Arabic keeps its own
        /// direction and does not reorder the sentence around it.
        ///
        /// **When the sentence is, not when the language is.** An Arabic
        /// translation with no Arabic letters in it ("%lld%% · %@", a
        /// download's progress) is not isolated by Foundation, and the table
        /// isolated it: `TextLookupTests` caught the difference the day the
        /// first such string reached Core (2026-10-17).
        func rendered(in language: String, isolating: Bool) -> String {
            switch self {
            case .integer(let value):
                return StringTable.grouped(value, language: language)
            case .text(let value):
                return isolating ? "\u{2068}\(value)\u{2069}" : value
            }
        }
    }

    /// `[language: [key: entry]]`. The source language (`en`) holds only
    /// what differs from its key: English plurals, mostly.
    let languages: [String: [String: Entry]]

    public init(languages: [String: [String: Entry]]) {
        self.languages = languages
    }

    /// Reads a String Catalog (`.xcstrings`) as Xcode writes it: a string
    /// unit, or a plural variation of string units, per key and language.
    public init(catalogue: String) {
        struct Unit: Decodable { let value: String? }
        struct Form: Decodable { let stringUnit: Unit? }
        struct Variations: Decodable { let plural: [String: Form]? }
        struct Localization: Decodable { let stringUnit: Unit?; let variations: Variations? }
        struct Item: Decodable { let localizations: [String: Localization]? }
        struct Catalogue: Decodable { let strings: [String: Item] }

        var languages: [String: [String: Entry]] = [:]
        let decoded = try? JSONDecoder().decode(Catalogue.self, from: Data(catalogue.utf8))
        for (key, item) in decoded?.strings ?? [:] {
            for (language, localization) in item.localizations ?? [:] {
                if let plural = localization.variations?.plural {
                    let forms = plural.compactMapValues { $0.stringUnit?.value }
                    if !forms.isEmpty { languages[language, default: [:]][key] = .plural(forms) }
                } else if let value = localization.stringUnit?.value {
                    languages[language, default: [:]][key] = .text(value)
                }
            }
        }
        self.init(languages: languages)
    }

    /// The text for `key` in `language`, formatted with `arguments`. Falls
    /// back from `pt-BR` to `pt`, then to English, then to the key itself,
    /// which is the English: as a missing string does on iOS.
    public func text(_ key: String, arguments: [Argument], language: String) -> String {
        for candidate in Self.fallbacks(for: language) {
            guard let entry = languages[candidate]?[key] else { continue }
            switch entry {
            case .text(let format):
                return Self.format(format, arguments, language: candidate)
            case .plural(let forms):
                // The count is the first number passed, as the catalogue's
                // plural has no substitutions to say otherwise.
                var count: Int64 = 0
                for case .integer(let number) in arguments {
                    count = number
                    break
                }
                let form = PluralRule.category(for: count, language: candidate)
                guard let format = forms[form] ?? forms["other"] else { continue }
                return Self.format(format, arguments, language: candidate)
            }
        }
        return Self.format(key, arguments, language: "en")
    }

    static func fallbacks(for language: String) -> [String] {
        var chain = [language]
        if let base = language.split(separator: "-").first.map(String.init), base != language {
            chain.append(base)
        }
        if !chain.contains("en") { chain.append("en") }
        return chain
    }

    /// Which of `available` a reader who prefers `preferred`, in order, gets:
    /// an exact match first (`pt-BR`, `en-US`), then the language alone
    /// (`de-AT` reads `de`, `pt-PT` reads `pt-BR`), else English.
    public static func language(for preferred: [String], available: [String]) -> String {
        for wanted in preferred.map({ $0.replacingOccurrences(of: "_", with: "-") }) {
            if let exact = available.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
                return exact
            }
            let base = wanted.split(separator: "-").first.map(String.init) ?? wanted
            if let same = available.first(where: { $0.split(separator: "-").first.map(String.init) == base }) {
                return same
            }
        }
        return "en"
    }

    public var availableLanguages: [String] { Array(Set(languages.keys).union(["en"])).sorted() }

    /// `String(format:)`'s handling of the specifiers the catalogue uses
    /// (`%@`, `%lld`, `%d`, numbered `%2$@`, `%%`), over arguments already
    /// rendered. Not `String(format:)` itself: on Android a `String` is not a
    /// `CVarArg`, and an unknown specifier must read as itself, not crash.
    static func format(_ format: String, _ arguments: [Argument], language: String = "en") -> String {
        var result = ""
        var next = 0
        let isolating = isRightToLeft(language) && containsRightToLeftText(format)
        var index = format.startIndex
        while index < format.endIndex {
            let character = format[index]
            guard character == "%" else {
                result.append(character)
                index = format.index(after: index)
                continue
            }
            var cursor = format.index(after: index)
            if cursor < format.endIndex, format[cursor] == "%" {
                result.append("%")
                index = format.index(after: cursor)
                continue
            }
            var digits = ""
            while cursor < format.endIndex, format[cursor].isASCII, format[cursor].isNumber {
                digits.append(format[cursor])
                cursor = format.index(after: cursor)
            }
            var position: Int?
            if !digits.isEmpty, cursor < format.endIndex, format[cursor] == "$" {
                position = Int(digits)
                cursor = format.index(after: cursor)
            } else if !digits.isEmpty {
                // A width, which the catalogue never uses: leave it as written.
                result.append(contentsOf: format[index..<cursor])
                index = cursor
                continue
            }
            var conversion = ""
            while cursor < format.endIndex, "lhqzjt".contains(format[cursor]) {
                conversion.append(format[cursor])
                cursor = format.index(after: cursor)
            }
            guard cursor < format.endIndex, "@duifs".contains(format[cursor]) else {
                result.append(contentsOf: format[index..<cursor])
                index = cursor
                continue
            }
            let slot = (position ?? (next + 1)) - 1
            if position == nil { next += 1 }
            if arguments.indices.contains(slot) { result += arguments[slot].rendered(in: language, isolating: isolating) }
            index = format.index(after: cursor)
        }
        return result
    }
}

extension StringTable {
    static func isRightToLeft(_ language: String) -> Bool {
        ["ar", "he", "fa", "ur"].contains(base(of: language))
    }

    /// Whether any letter in `text` is written right to left: Hebrew, Arabic
    /// and the scripts between, and their presentation forms. Swift exposes no
    /// bidi class, and these blocks are every right-to-left letter the
    /// catalogue's languages use.
    static func containsRightToLeftText(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: true
            default: false
            }
        }
    }

    /// Thousands grouped by CLDR's separator for the language, written out
    /// rather than asked of a formatter: ICU on Android would also swap
    /// Arabic's digits, which Foundation does not do here.
    static func grouped(_ value: Int64, language: String) -> String {
        let digits = String(value.magnitude)
        let separator: String
        var minimumGrouping = 1
        switch base(of: language) {
        case "de", "nl", "pt", "tr": separator = "."
        case "es", "it": separator = "."; minimumGrouping = 2
        case "fr": separator = "\u{202F}"
        default: separator = ","
        }
        guard digits.count > 3 + (minimumGrouping - 1) else { return value < 0 ? "-" + digits : digits }
        var groups: [Substring] = []
        var end = digits.endIndex
        while end > digits.startIndex {
            let start = digits.index(end, offsetBy: -3, limitedBy: digits.startIndex) ?? digits.startIndex
            groups.insert(digits[start..<end], at: 0)
            end = start
        }
        return (value < 0 ? "-" : "") + groups.joined(separator: separator)
    }

    static func base(of language: String) -> String {
        language.split(separator: "-").first.map(String.init) ?? language
    }
}

/// CLDR's cardinal plural rules for the languages QuietCast ships, for whole
/// numbers, which are the only counts it pluralises.
public enum PluralRule {
    public static func category(for count: Int64, language: String) -> String {
        let n = count < 0 ? -count : count
        switch language.split(separator: "-").first.map(String.init) ?? language {
        case "ar":
            switch n {
            case 0: return "zero"
            case 1: return "one"
            case 2: return "two"
            default:
                switch n % 100 {
                case 3...10: return "few"
                case 11...99: return "many"
                default: return "other"
                }
            }
        case "fr", "pt":
            return n <= 1 ? "one" : (n != 0 && n % 1_000_000 == 0 ? "many" : "other")
        case "es", "it":
            return n == 1 ? "one" : (n != 0 && n % 1_000_000 == 0 ? "many" : "other")
        default:
            return n == 1 ? "one" : "other"
        }
    }
}
