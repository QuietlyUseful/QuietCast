import Foundation

public struct OnboardingPageDisplayState: Equatable, Sendable {
    public var title: String
    public var message: String
    public var systemImage: String

    public init(title: String, message: String, systemImage: String) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
    }
}

/// First-run copy.
///
/// Rewritten for the self-hosted pivot: the RSS-era pages sold "no app-injected
/// ads" and OPML import, neither of which the app does any more.
///
/// The Claude Design project specifies four steps — welcome, Navidrome,
/// Audiobookshelf, done — with the two middle ones being connection forms. Those
/// forms are not duplicated here: `ServerSetupView` already is the connection
/// flow, and a second copy inside onboarding would be one more place for the
/// error handling and trust prompts to drift. Onboarding explains, then hands
/// over to it.
public enum OnboardingDisplayState {
    /// **A computed property, not a stored `let`.** A stored one is
    /// initialised once per process, at first use, and would freeze whatever
    /// language was current then — wrong the moment onboarding is replayed
    /// from Settings after the phone's language has changed, and wrong in the
    /// test that checks a translation. Rebuilt on each read; four strings.
    public static var pages: [OnboardingPageDisplayState] { pages() }

    /// - Parameter locale: `nil` for the reader's own language. `OnboardingCopyTests`
    ///   passes `en`, because what it checks is that the *promises in the copy*
    ///   match what the app does — a claim about the source text, not about
    ///   whichever language the simulator happens to be set to.
    public static func pages(locale: Locale? = nil) -> [OnboardingPageDisplayState] {
        [
            .init(
                title: CoreStrings.text("Your library, your server", locale: locale),
                message: CoreStrings.text("Music, audiobooks and podcasts from hardware you own — in one calm, unified player.", locale: locale),
                systemImage: "externaldrive.connected.to.line.below.fill"
            ),
            .init(
                title: CoreStrings.text("Two servers, one app", locale: locale),
                message: CoreStrings.text("Navidrome serves your music. Audiobookshelf serves your audiobooks and podcasts. Connect either on its own, or both.", locale: locale),
                systemImage: "square.stack.3d.up.fill"
            ),
            .init(
                title: CoreStrings.text("Yours, offline and in the car", locale: locale),
                // Says what is free and what is bought, here, before a
                // server is connected. "Download anything … browse it all
                // from CarPlay" was true until those two became QuietCast
                // Pro, and a first screen that promises what a later one
                // charges for is how an app earns a one-star review.
                message: carMessage(locale: locale),
                systemImage: "arrow.down.circle.fill"
            ),
            .init(
                title: CoreStrings.text("Nothing leaves your network", locale: locale),
                message: privacyMessage(locale: locale),
                systemImage: "lock.shield.fill"
            )
        ]
    }

    // The two pages that name the platform. Android's sentences are English
    // until phase 6 brings Android-only strings into the catalogue
    // (docs/android/shared-code.md §14).
    private static func carMessage(locale: Locale?) -> String {
        #if os(Android)
        CoreStrings.text("Download for the tunnel or the plane, and carry on from Android Auto. Streaming is free. QuietCast Pro, bought once, adds unlimited downloads and your whole library in the car.", locale: locale)
        #else
        CoreStrings.text("Download for the tunnel or the plane, and carry on from CarPlay. Streaming is free. QuietCast Pro, bought once, adds unlimited downloads and your whole library in the car.", locale: locale)
        #endif
    }

    private static func privacyMessage(locale: Locale?) -> String {
        #if os(Android)
        CoreStrings.text("No accounts, no ads, no listening data sent anywhere. Your credentials are encrypted on this device and never backed up.", locale: locale)
        #else
        CoreStrings.text("No accounts, no ads, no listening data sent anywhere. Your credentials are stored in the device Keychain.", locale: locale)
        #endif
    }
}
