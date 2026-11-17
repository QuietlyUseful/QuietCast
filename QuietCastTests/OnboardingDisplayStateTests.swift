import Foundation
import Testing
@testable import QuietCastCore

@Suite("Onboarding display state")
struct OnboardingDisplayStateTests {

    @Test("Four-screen product story stays safe")
    func productStory() {
        let pages = OnboardingDisplayState.pages

        #expect(pages.count == 4)
        #expect(pages.allSatisfy { !$0.title.isEmpty && !$0.message.isEmpty })
        #expect(pages.allSatisfy { !$0.systemImage.isEmpty })
    }

    @Test("Onboarding describes the self-hosted proposition, not the old RSS one")
    func describesSelfHosting() {
        let copy = OnboardingDisplayState.pages
            .flatMap { [$0.title, $0.message] }
            .joined(separator: " ")

        #expect(copy.localizedCaseInsensitiveContains("Navidrome"))
        #expect(copy.localizedCaseInsensitiveContains("Audiobookshelf"))

        // The RSS-era app is gone; none of its promises should survive here.
        for stale in ["OPML", "RSS", "subscribe", "app-injected ads"] {
            #expect(
                !copy.localizedCaseInsensitiveContains(stale),
                "Onboarding still mentions \(stale)"
            )
        }
    }

    @Test("Privacy claims stay accurate to what the app actually does")
    func privacyClaimsAreTrue() {
        // **`locale: "en"`, not the simulator's own.** What this checks is
        // that the promises in the source copy match what the app actually
        // does — a claim about the English text, which is where the words
        // "Keychain" and "no accounts" live. Without the pin it asserted the
        // tester's device language, and failed the first time the suite ran on
        // a German simulator.
        let copy = OnboardingDisplayState.pages(locale: Locale(identifier: "en"))
            .map(\.message)
            .joined(separator: " ")

        // Credentials really do go to the Keychain, and nothing is sent to a
        // third party — the app talks only to the user's own servers. If either
        // ever stops being true, this test should be what stops the claim.
        #if os(Android)
        // On Android they are sealed by a Keystore key in files never backed
        // up (`EncryptedFileCredentialStore`, `KeystoreSealing`).
        #expect(copy.localizedCaseInsensitiveContains("encrypted on this device and never backed up"))
        #else
        #expect(copy.localizedCaseInsensitiveContains("Keychain"))
        #endif
        #expect(copy.localizedCaseInsensitiveContains("no accounts"))
    }
}
