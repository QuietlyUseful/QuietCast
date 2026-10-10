import SwiftUI
import QuietCastCore

struct AboutSettingsView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    appIcon
                    Text("QuietCast")
                        .font(.title2.weight(.bold))
                    Text(versionLine)
                        .font(.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                // One element, one announcement. Three separate labels made
                // VoiceOver read the wordmark and then spell out a build number
                // as though it were a control.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("QuietCast, \(versionLine)")

                SettingsTextRow(
                    title: "QuietCast",
                    detail: "A player for the music, audiobooks and podcasts on servers you own. By Quietly Useful."
                )
                SettingsTextRow(
                    title: "Playback",
                    detail: "Streams from your Navidrome and Audiobookshelf servers, or plays what you have downloaded. No accounts, no ads, no third-party services."
                )
            }

            // Both URLs are `nil`-checked rather than force-unwrapped, even
            // though these two literals never fail to parse — a shipping
            // build has no force-unwrapped `URL(string:)` anywhere, and a
            // row that quietly disappears if that ever stopped being true
            // is a smaller failure than a launch crash on the About screen.
            if let privacyPolicyURL = QuietLinks.privacy {
                Section {
                    // Somewhere to go when Help did not answer it. The page
                    // has the common questions and the way to get in touch.
                    if let supportURL = QuietLinks.support {
                        Link(destination: supportURL) {
                            SettingsSummaryRow(
                                title: "Support",
                                subtitle: String(localized: "Common questions, and how to get in touch"),
                                systemImage: "questionmark.bubble",
                                iconColour: QuietColours.textSecondary,
                                showsChevron: true
                            )
                        }
                    }
                    Link(destination: privacyPolicyURL) {
                        SettingsSummaryRow(
                            title: "Privacy Policy",
                            subtitle: String(localized: "How QuietCast handles your data"),
                            systemImage: "hand.raised",
                            iconColour: QuietColours.textSecondary,
                            showsChevron: true
                        )
                    }
                    if let termsURL = QuietLinks.terms {
                        Link(destination: termsURL) {
                            SettingsSummaryRow(
                                title: "Terms & Conditions",
                                subtitle: String(localized: "The agreement for using QuietCast"),
                                systemImage: "doc.text",
                                iconColour: QuietColours.textSecondary,
                                showsChevron: true
                            )
                        }
                    }
                }
            }
        }
        .quietSettingsScreen(title: "About")
    }

    private var versionLine: String {
        String(localized: "Version \(Bundle.main.releaseVersionNumber ?? "1.0") (\(Bundle.main.buildVersionNumber ?? "1"))")
    }

    // The addresses themselves are `QuietLinks`, shared with the paywall.

    /// The mark from the asset catalogue, not `UIImage(named: "AppIcon")`.
    ///
    /// An app icon compiled into the catalogue's icon slot is not reliably
    /// retrievable by name — the old code fell back to `UIImage()`, so this
    /// screen was one packaging detail away from showing an empty 80pt box
    /// above the wordmark, on the screen a reviewer is most likely to open.
    /// `LaunchLogo` is an ordinary image asset and simply exists.
    private var appIcon: some View {
        Image("LaunchLogo")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(QuietColours.accent)
            .frame(width: 76, height: 76)
    }
}

extension Bundle {
    var releaseVersionNumber: String? {
        infoDictionary?["CFBundleShortVersionString"] as? String
    }

    var buildVersionNumber: String? {
        infoDictionary?["CFBundleVersion"] as? String
    }
}
