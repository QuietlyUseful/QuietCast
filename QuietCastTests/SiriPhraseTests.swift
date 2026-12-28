import Foundation
import Testing

/// Siri, in the listener's own language.
///
/// **A phrase is not a `Text`, and nothing extracts it.** The compiler's
/// string extractor never sees an `AppShortcutPhrase`, so the phrases were in
/// no catalogue, and with no phrase table the build trains Siri on the English
/// phrase in every language. Nothing failed and nothing looked wrong: the
/// only place it showed was `Metadata.appintents/root.ssu.yaml` in the built
/// app, which under `locale: de` listed "Play ${applicationName}" (read on
/// 2026-10-02). A German listener had to speak English to their phone, or,
/// more likely, never learned it could be spoken to.
///
/// `tools/l10n/shortcuts.py` writes the table from `siri-phrases.json`. This
/// checks what was actually compiled into the app.
@Suite("Siri is offered phrases in every language the app ships in")
struct SiriPhraseTests {

    /// The seven the app is translated into. **Not Arabic**: QuietCast is not
    /// made in it (2026-12-26), and this list still naming it was the one
    /// thing the removal missed, found by the first full run after it.
    private static let languages = ["de", "es", "fr", "it", "nl", "pt-BR", "tr"]

    /// The compiled table for one language: `"#!SET#!_<first English
    /// phrase>[n]"` to the nth phrase in that language.
    private static func phrases(in language: String) -> [String: String] {
        guard let url = Bundle.main.url(
            forResource: "AppShortcuts",
            withExtension: "strings",
            subdirectory: nil,
            localization: language
        ) else { return [:] }
        return (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }

    // iOS only: Siri phrases are iOS's (App Shortcuts); Android has none.
    #if canImport(Darwin)
    @Test("Every language has a phrase for each of the seven shortcuts")
    func everyShortcutInEveryLanguage() {
        let english = Self.phrases(in: "en")
        // One `[0]` per shortcut.
        let shortcuts = english.keys.filter { $0.hasSuffix("[0]") }
        #expect(shortcuts.count == 7, "found \(shortcuts.sorted())")

        for language in Self.languages {
            let table = Self.phrases(in: language)
            #expect(!table.isEmpty, "no Siri phrases at all for \(language)")
            for shortcut in shortcuts {
                #expect(table[shortcut] != nil, "\(language) has no phrase for \(shortcut)")
            }
        }
        #expect(Self.phrases(in: "ar").isEmpty, "Siri is offered Arabic phrases, which QuietCast is not made in")
    }
    #endif

    /// A phrase without the app's name is refused by the build. One that
    /// loses `${item}` asks Siri to play nothing in particular.
    @Test("Every phrase keeps the app's name, and the thing to play where there is one")
    func placeholdersSurvive() {
        for language in Self.languages + ["en"] {
            for (key, phrase) in Self.phrases(in: language) {
                #expect(
                    phrase.contains("${applicationName}"),
                    "\(language): “\(phrase)” has no app name"
                )
                #expect(
                    key.contains("${item}") == phrase.contains("${item}"),
                    "\(language): “\(phrase)” does not match \(key) on ${item}"
                )
            }
        }
    }

    /// The fault itself: a table that exists and still says the English.
    @Test("No language is offered the English phrase as its own")
    func notEnglishInDisguise() {
        let english = Set(Self.phrases(in: "en").values)
        for language in Self.languages {
            let borrowed = Self.phrases(in: language).values.filter(english.contains)
            #expect(borrowed.isEmpty, "\(language) repeats the English: \(borrowed.sorted())")
        }
    }
}
