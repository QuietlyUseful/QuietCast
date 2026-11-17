#if canImport(Darwin)
import Foundation

/// Localised text that originates in `QuietCastCore`.
///
/// **The bundle is the whole point.** `String(localized:)` resolves against
/// `Bundle.main`, which from inside a framework is the *app* — so a Core string
/// looked up without an explicit bundle finds nothing and silently falls back
/// to its own key. That failure is invisible in English, because the key **is**
/// the English text: everything looks right until somebody switches the phone
/// to German, which is exactly how the onboarding pages shipped untranslated
/// while every button around them was translated.
///
/// So Core has a catalogue of its own, and this is the only way into it.
///
/// The text-lookup port (docs/android/shared-code.md §3): this is the Apple
/// adapter, Foundation's own lookup. **The argument stays a
/// `String.LocalizationValue`**, because that type is how Xcode's extractor
/// finds Core's strings at all; `CoreStrings+Android.swift` gives Android the
/// same spelling over a `StringTable`.
public enum CoreStrings {
    /// Core's bundle, found through a type that lives in it.
    ///
    /// Not `Bundle.module`: SwiftPM only synthesises that for a target with
    /// declared resources, and `Package.swift` has none — `swift build` is kept
    /// working as a fast syntax check for Core, and this would break it.
    /// `Bundle(for:)` needs a class, hence the token.
    public static let bundle = Bundle(for: BundleToken.self)

    /// The language Core's strings resolve in right now: `de`, `pt-BR`, `en`.
    ///
    /// For anything that *stores* text made from this catalogue and needs to
    /// know later whether it is still in the reader's language. See
    /// `LibraryCache`.
    public static var language: String {
        bundle.preferredLocalizations.first ?? "en"
    }

    /// Looks up one string in Core's catalogue.
    ///
    /// The argument is a `String.LocalizationValue`, so interpolation works and
    /// the extractor turns each `\(…)` into a positional specifier — which is
    /// what lets a translation reorder them, and German and Turkish both need
    /// to.
    /// - Parameter locale: which language to resolve in. `nil` — the default,
    ///   and what every caller in the app passes — means the reader's own.
    ///   **Tests pass `en` explicitly**, because a test asserting on English
    ///   copy is asserting on the *source* text, and running the suite on a
    ///   simulator set to German is how three of them were caught doing it
    ///   implicitly.
    public static func text(
        _ value: String.LocalizationValue,
        locale: Locale? = nil
    ) -> String {
        guard let locale else { return String(localized: value, bundle: bundle) }
        return String(localized: value, bundle: languageBundle(for: locale), locale: locale)
    }

    /// The `.lproj` sub-bundle for one language.
    ///
    /// **`String(localized:locale:)`'s `locale` does not choose the language.**
    /// It selects the formatting rules — how a number or a date is written —
    /// while the *strings* still come from whichever localisation the bundle
    /// itself prefers, which is the device's. Passing `en` therefore looked
    /// like it pinned the language and did nothing at all; the German
    /// assertions failed exactly as before. Selecting the language means
    /// resolving its bundle by hand.
    ///
    /// Falls back to the framework bundle when the language is not one that
    /// ships, so an unknown identifier reads as the development language
    /// rather than crashing.
    private static func languageBundle(for locale: Locale) -> Bundle {
        let code = locale.identifier
        let candidates: [String?] = [
            code,
            code.replacingOccurrences(of: "_", with: "-"),
            locale.language.languageCode?.identifier
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let path = bundle.path(forResource: candidate, ofType: "lproj"),
               let resolved = Bundle(path: path) {
                return resolved
            }
        }
        return bundle
    }

    private final class BundleToken {}
}
#endif
