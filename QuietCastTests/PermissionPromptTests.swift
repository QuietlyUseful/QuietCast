import Foundation
import Testing

/// The one sentence iOS shows on QuietCast's behalf.
///
/// When the app first reaches a server on the home network, iOS asks whether
/// it may, and shows the app's reason. That reason is a single English
/// sentence in `Info.plist`, and iOS shows it to everybody unless an
/// `InfoPlist.strings` beside each language says otherwise. Every screen of
/// the app was translated and this, the only moment it asks the listener for
/// anything, was not. Nothing fails without the table: the prompt is simply
/// in English, on a phone where nothing else is.
@Suite("The permission prompt is in the listener's language")
struct PermissionPromptTests {

    private static let languages = ["ar", "de", "es", "fr", "it", "nl", "pt-BR", "tr"]

    private static func prompts(in language: String) -> [String: String] {
        guard let url = Bundle.main.url(
            forResource: "InfoPlist",
            withExtension: "strings",
            subdirectory: nil,
            localization: language
        ) else { return [:] }
        return (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }

    /// Every `…UsageDescription` the app declares, not a list kept here: a
    /// second permission added later is checked without anyone remembering to.
    private static var declared: [String: String] {
        (Bundle.main.infoDictionary ?? [:])
            .filter { $0.key.hasSuffix("UsageDescription") }
            .compactMapValues { $0 as? String }
    }

    // iOS only: Reads the iOS app's Info.plist; Android asks for no such permission.
    #if canImport(Darwin)
    @Test("The app does ask for local network access, with a reason")
    func declaresTheReason() {
        // `Bundle.main.infoDictionary` is already localised, so this is the
        // sentence in whatever language the test runs in. That it exists is
        // the point.
        #expect(Self.declared["NSLocalNetworkUsageDescription"]?.isEmpty == false)
    }
    #endif

    @Test("Every reason is translated into every language")
    func everyReasonInEveryLanguage() {
        let english = Self.prompts(in: "en")
        for key in Self.declared.keys {
            for language in Self.languages {
                let translated = Self.prompts(in: language)[key]
                #expect(translated?.isEmpty == false, "\(key) has no \(language)")
                if let translated, let source = english[key] {
                    #expect(translated != source, "\(key) is the English sentence in \(language)")
                }
            }
        }
    }
}
