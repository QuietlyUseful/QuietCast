import SwiftUI
import QuietCastCore

struct SettingsRootView: View {
    /// Sends the user back through onboarding. Owned by the root, which is what
    /// holds the flag, so Settings does not have to reach for `@AppStorage`
    /// that something else is the source of truth for.
    var replayOnboarding: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ServerStore.self) private var servers
    @Environment(ListeningSettings.self) private var listening
    @Environment(DownloadManager.self) private var downloads
    @Environment(ProStore.self) private var pro
    @State private var showingServerSetup = false
    @AppStorage(PreferenceKey.downloadsAllowCellular) private var allowsCellular = false
    @State private var navigationPath = NavigationPath()
    @State private var refresh = RefreshState.idle

    /// Where the "Refresh libraries" row has got to. Said in the row itself
    /// rather than in a toast, because Settings is a sheet and the app's
    /// toast is drawn beneath it.
    private enum RefreshState { case idle, refreshing, done }

    /// The App Store listing, for the Share row.
    ///
    /// `nil`-checked rather than force-unwrapped, matching `AboutSettingsView`:
    /// a shipping build has no force-unwrapped `URL(string:)` anywhere, and a
    /// row that quietly disappears is a smaller failure than a launch crash in
    /// Settings.
    ///
    /// **This 404s until the app is approved**, which was a deliberate choice —
    /// it is the address that is correct forever afterwards, and it is what
    /// gives Messages the App Store card. Checked 2026-09-05.
    private static let appStoreURL = URL(string: "https://apps.apple.com/app/id6774639678")

    /// The same listing, opened straight onto the review sheet.
    ///
    /// **A row, as well as the system prompt.** `requestReview` is rationed —
    /// three times a year, and it may show nothing at all without saying so —
    /// so it can never be the only way to leave a review. Somebody who has just
    /// decided they like the app has to be able to act on that when *they*
    /// choose, which is what this is; the automatic prompt only exists to catch
    /// the people who never think to look in Settings.
    ///
    /// `?action=write-review` is the documented query for it, and it opens the
    /// write sheet directly rather than the listing. **This 404s until the app
    /// is approved**, the same as the Share row above and for the same reason.
    private static let reviewURL = URL(
        string: "https://apps.apple.com/app/id6774639678?action=write-review"
    )

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                // One hue for everything that acts, one for the two rows that
                // only explain. Settings previously carried nine unrelated
                // colours — blue, green, purple, orange, magenta, cyan and two
                // greys — in an app whose stated rule is that colour means media
                // kind and nothing else. None of these rows is a media kind, so
                // none of them earns a hue of its own.
                Section {
                    // Presented from here rather than routed to the root, because
                    // Settings is itself a sheet — asking the root to raise a
                    // second one while this is up would conflict.
                    Button {
                        showingServerSetup = true
                    } label: {
                        SettingsSummaryRow(
                            title: "Servers",
                            subtitle: serversSubtitle,
                            systemImage: "externaldrive.badge.wifi",
                            iconColour: QuietColours.accent,
                            showsChevron: true
                        )
                    }
                    .buttonStyle(.plain)

                    // The visible way to pick up a change made on the server,
                    // such as a book tidied up in Audiobookshelf. Pull to
                    // refresh does the same thing, and nobody can see it.
                    Button {
                        Task {
                            refresh = .refreshing
                            await servers.refreshContent()
                            refresh = .done
                        }
                    } label: {
                        SettingsSummaryRow(
                            title: "Refresh libraries",
                            subtitle: refreshSubtitle,
                            systemImage: "arrow.clockwise",
                            iconColour: QuietColours.accent
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(refresh == .refreshing || servers.connections.isEmpty)
                }

                // Its own section, between what the app is connected to and
                // how it behaves: the one row here that is about the app
                // itself. Pushed rather than raised, because Settings is
                // already a sheet.
                Section {
                    NavigationLink(value: SettingsDestination.pro) {
                        SettingsSummaryRow(
                            title: "QuietCast Pro",
                            subtitle: proSubtitle,
                            systemImage: pro.isPro ? "checkmark.seal.fill" : "seal",
                            iconColour: QuietColours.accent
                        )
                    }
                }

                Section {
                    NavigationLink(value: SettingsDestination.privacy) {
                        // The old line claimed the library stays on device. It
                        // comes from the user's own server, and book and podcast
                        // positions sync back to Audiobookshelf — saying
                        // otherwise is a promise the app does not keep.
                        SettingsSummaryRow(title: "Privacy", subtitle: String(localized: "Your servers only. No accounts, no analytics"), systemImage: "hand.raised", iconColour: QuietColours.accent)
                    }
                    NavigationLink(value: SettingsDestination.downloads) {
                        SettingsSummaryRow(
                            title: "Downloads",
                            subtitle: downloadsSubtitle,
                            systemImage: "arrow.down.to.line",
                            iconColour: QuietColours.accent
                        )
                    }
                    NavigationLink(value: SettingsDestination.storage) {
                        // Counts come from the real download manager. This used
                        // to read the RSS-era store, which is why it claimed
                        // fifty items totalling a few bytes.
                        SettingsSummaryRow(
                            title: "Storage",
                            subtitle: storageSubtitle,
                            systemImage: "externaldrive",
                            iconColour: QuietColours.accent
                        )
                    }
                    NavigationLink(value: SettingsDestination.listening) {
                        SettingsSummaryRow(title: "Listening", subtitle: String(localized: "\(Int(listening.skipBackSeconds))s back · \(Int(listening.skipForwardSeconds))s forward · \(listening.defaultSpeed.label)"), systemImage: "slider.horizontal.3", iconColour: QuietColours.accent)
                    }
                    NavigationLink(value: SettingsDestination.podcasts) {
                        SettingsSummaryRow(
                            title: "Podcasts",
                            subtitle: podcastsSubtitle,
                            systemImage: "antenna.radiowaves.left.and.right",
                            iconColour: QuietColours.accent
                        )
                    }
                }

                Section {
                    NavigationLink(value: SettingsDestination.help) {
                        // Was "Sponsor messages, search and RSS" — three things
                        // this app no longer has anywhere in it.
                        SettingsSummaryRow(title: "Help", subtitle: String(localized: "Servers, downloads and playback"), systemImage: "questionmark.circle", iconColour: QuietColours.textSecondary)
                    }
                    // For the tour, which finds its way in every language.
                    .accessibilityIdentifier("settings.help")
                    NavigationLink(value: SettingsDestination.about) {
                        SettingsSummaryRow(title: "About", subtitle: String(localized: "QuietCast by Quietly Useful"), systemImage: "info.circle", iconColour: QuietColours.textSecondary)
                    }
                    if let reviewLink = Self.reviewURL {
                        Link(destination: reviewLink) {
                            SettingsSummaryRow(
                                title: "Rate QuietCast",
                                subtitle: String(localized: "Leave a review on the App Store"),
                                systemImage: "star",
                                iconColour: QuietColours.textSecondary,
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    if let appLink = Self.appStoreURL {
                        // A `ShareLink`, not a button that raises a
                        // `UIActivityViewController`. Since iOS 17, a `ShareLink`
                        // present on screen is also what makes the "hold two
                        // iPhones together" AirDrop gesture offer this app's
                        // content — that behaviour comes from the view existing,
                        // not from anything the user taps, so replacing this with
                        // a hand-rolled sheet would silently lose the gesture the
                        // Help screen tells people about.
                        //
                        // The link is deliberately all it shares. Nothing here
                        // touches a server address or a credential, which is what
                        // lets the row exist at all in an app that promises
                        // nothing leaves the device.
                        ShareLink(
                            item: appLink,
                            subject: Text("QuietCast"),
                            message: Text("QuietCast plays the music, audiobooks and podcasts on servers you own.")
                        ) {
                            SettingsSummaryRow(
                                title: "Share QuietCast",
                                subtitle: String(localized: "Send someone a link to the app"),
                                systemImage: "square.and.arrow.up",
                                iconColour: QuietColours.textSecondary,
                                showsChevron: true
                            )
                        }
                    }
                }


            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(QuietColours.background.ignoresSafeArea())
            .sheet(isPresented: $showingServerSetup) {
                ServerSetupView()
            }
            .navigationTitle("Settings")
            // Presented as a sheet, so it needs a visible way out. Swiping down
            // works but is not discoverable, and is unavailable to anyone using
            // Switch Control or VoiceOver gestures.
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsDestination.self) { destination in
                settingsDestinationView(destination)
            }
        }
    }

    // What each row says is Core's (`SettingsSummary`), which Android's
    // Settings says too.
    private var proSubtitle: String { SettingsSummary.pro(isPro: pro.isPro) }

    private var downloadsSubtitle: String { SettingsSummary.downloads(allowsCellular: allowsCellular) }

    private var refreshSubtitle: String {
        switch refresh {
        case .idle: SettingsSummary.Refresh.idle.subtitle
        case .refreshing: SettingsSummary.Refresh.refreshing.subtitle
        case .done: SettingsSummary.Refresh.done.subtitle
        }
    }

    private var serversSubtitle: String { SettingsSummary.servers(servers) }

    private var podcastsSubtitle: String {
        SettingsSummary.podcasts(announces: listening.announcesNewEpisodes, downloadsNew: pro.downloadsNewEpisodes())
    }

    private var storageSubtitle: String {
        SettingsSummary.storage(count: downloads.manifests.count, bytes: downloads.bytesOnDisk)
    }

    @ViewBuilder
    private func settingsDestinationView(_ destination: SettingsDestination) -> some View {
        switch destination {
        case .downloads:
            DownloadSettingsView()
        case .privacy:
            PrivacySettingsView()
        case .storage:
            StorageSettingsView()
        case .listening:
            ListeningControlsSettingsView()
        case .podcasts:
            PodcastSettingsView()
        case .help:
            HelpSettingsView(replayOnboarding: replayOnboarding)
        case .about:
            AboutSettingsView()
        case .pro:
            ProContent()
                .navigationBarTitleDisplayMode(.inline)
        }
    }

}
