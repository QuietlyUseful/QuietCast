#if os(Android)
import Foundation
import Observation
import Synchronization

/// The text-lookup port on Android, where Foundation has no
/// `String.LocalizationValue` and no catalogue lookup. Call sites read as on
/// iOS (`CoreStrings.text("\(count) albums")`): the interpolation builds the
/// key the extractor would have (`%lld albums`) and keeps the arguments, and
/// `StringTable.core`, generated from the same `.xcstrings`, answers.
extension String {
    public struct LocalizationValue: ExpressibleByStringInterpolation, Sendable {
        let key: String
        let arguments: [StringTable.Argument]

        public init(stringLiteral value: String) {
            key = value
            arguments = []
        }

        public init(stringInterpolation: StringInterpolation) {
            key = stringInterpolation.key
            arguments = stringInterpolation.arguments
        }

        public struct StringInterpolation: StringInterpolationProtocol, Sendable {
            var key = ""
            var arguments: [StringTable.Argument] = []

            public init(literalCapacity: Int, interpolationCount: Int) {}

            public mutating func appendLiteral(_ literal: String) {
                key += literal.replacingOccurrences(of: "%", with: "%%")
            }

            public mutating func appendInterpolation<T: BinaryInteger>(_ value: T) {
                key += "%lld"
                arguments.append(.integer(Int64(value)))
            }

            public mutating func appendInterpolation(_ value: String) {
                key += "%@"
                arguments.append(.text(value))
            }

            public mutating func appendInterpolation<T: CustomStringConvertible>(_ value: T) {
                key += "%@"
                arguments.append(.text(value.description))
            }
        }
    }
}

public enum CoreStrings {
    /// The language Core's strings resolve in: one the table has, chosen from
    /// the reader's preferred languages.
    public static var language: String {
        StringTable.language(for: AndroidLanguages.shared.preferred, available: StringTable.core.availableLanguages)
    }

    /// Android's own language list, as BCP 47 tags (`de-DE`, `pt-BR`), which
    /// the app hands over: native Swift on Android is not told the system's or
    /// the app's language. Observable, so a facade that read a Core string
    /// copies it again in the new language.
    public static func usePreferredLanguages(_ tags: [String]) {
        AndroidLanguages.shared.preferred = tags
    }

    public static func text(_ value: String.LocalizationValue, locale: Locale? = nil) -> String {
        let language = locale.map {
            StringTable.language(for: [$0.identifier], available: StringTable.core.availableLanguages)
        } ?? language
        return StringTable.core.text(value.key, arguments: value.arguments, language: language)
    }
}

/// Read from any thread, set from the app's main thread.
@Observable
final class AndroidLanguages: @unchecked Sendable {
    static let shared = AndroidLanguages()

    @ObservationIgnored private let storage = Mutex<[String]>(["en"])

    var preferred: [String] {
        get {
            access(keyPath: \.preferred)
            return storage.withLock { $0 }
        }
        set {
            withMutation(keyPath: \.preferred) {
                storage.withLock { $0 = newValue }
            }
        }
    }
}
#endif
