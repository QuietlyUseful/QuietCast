import QuietCastCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// What happens when a podcast publishes something.
///
/// Both settings here are served by **one sweep** — `PodcastAutoDownloader`
/// finds what is new, and downloading it and announcing it are two things done
/// with that one answer. They live on one screen because separating them would
/// invite two sweeps with two ideas of what "new" means.
struct PodcastSettingsView: View {
    @Environment(ListeningSettings.self) private var listening
    @Environment(DownloadManager.self) private var downloads
    @Environment(ServerStore.self) private var servers
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(ProStore.self) private var pro

    @AppStorage(PreferenceKey.autoDownloadsNewEpisodes) private var autoDownload = false
    @State private var showingPro = false

    @State private var authorization: UNAuthorizationStatus?
    @State private var isChecking = false
    @State private var lastResult: String?

    private var hasPodcastServer: Bool {
        servers.connectedKinds.contains(.podcast)
    }

    var body: some View {
        @Bindable var listening = listening
        return List {
            if !hasPodcastServer {
                Section {
                    Text("Connect Audiobookshelf to use these.")
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                }
            }

            Section {
                Toggle("Tell me about new episodes", isOn: announceBinding)
                if isDenied {
                    // The toggle cannot turn itself on from here — only Settings
                    // can — so saying so and offering the way there beats a
                    // switch that flicks back with no explanation.
                    Button("Open Settings to allow notifications") { openSystemSettings() }
                        .font(QuietTypography.caption)
                }
            } header: {
                Text("Notifications")
            } footer: {
                // The honest version. QuietCast has no server of its own to push
                // from, so this is the device waking up and asking yours — and
                // iOS decides when that happens.
                Text("QuietCast checks your own server in the background and raises the notification from this iPhone — nothing is sent to anyone else. iOS decides when those checks run, so a new episode usually arrives within a few hours of being published rather than the moment it appears.")
            }

            Section {
                Toggle("Download new episodes", isOn: autoDownloadBinding)
                if !pro.isUnlocked(.automaticDownloads) {
                    // Said where the switch is, so it does not look broken
                    // when it will not stay on.
                    Button("Part of QuietCast Pro") { showingPro = true }
                        .font(QuietTypography.caption)
                }
            } header: {
                Text("Downloads")
            } footer: {
                Text("Episodes you have played or started are skipped, and no more than six are taken at a time, so a daily show cannot fill the device while you are not looking.")
            }

            Section {
                Button {
                    Task { await checkNow() }
                } label: {
                    if isChecking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Checking…")
                        }
                    } else {
                        Text("Check now")
                    }
                }
                .disabled(isChecking || !hasPodcastServer)

                if let lastResult {
                    Text(lastResult)
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                }
            } footer: {
                Text("Checks straight away, without waiting for iOS to schedule one.")
            }
        }
        .quietSettingsScreen(title: "Podcasts")
        .task { authorization = await EpisodeNotifier().authorizationStatus }
        .sheet(isPresented: $showingPro) {
            ProSheet(reason: .automaticDownloads)
        }
    }

    /// On only where it can actually happen, the same rule the notification
    /// switch above follows. Without QuietCast Pro the sweep is refused its
    /// downloads (`DownloadManager.admits`), so a switch left on would be a
    /// setting that says yes while nothing downloads; turning it on asks for
    /// Pro instead. Turning it off is always allowed.
    private var autoDownloadBinding: Binding<Bool> {
        Binding(
            get: { autoDownload && pro.isUnlocked(.automaticDownloads) },
            set: { wantsIt in
                guard wantsIt else {
                    autoDownload = false
                    return
                }
                if pro.isUnlocked(.automaticDownloads) {
                    autoDownload = true
                } else {
                    showingPro = true
                }
            }
        )
    }

    private var isDenied: Bool { authorization == .denied }

    /// Asks for permission at the moment the listener asks for the feature,
    /// which is the only moment they will understand the prompt — and the only
    /// one iOS gives.
    private var announceBinding: Binding<Bool> {
        Binding(
            get: { listening.announcesNewEpisodes && !isDenied },
            set: { wantsIt in
                guard wantsIt else {
                    listening.announcesNewEpisodes = false
                    return
                }
                Task {
                    let notifier = EpisodeNotifier()
                    let status = await notifier.authorizationStatus
                    if status == .notDetermined {
                        _ = await notifier.requestAuthorization()
                    }
                    let now = await notifier.authorizationStatus
                    authorization = now
                    // Only stored as on if it can actually happen. A setting
                    // that says yes while the system says no is a setting that
                    // lies every day until someone checks.
                    //
                    // `mayPost`, not `== .authorized`: a provisional grant is
                    // permission too, and this was a second copy of the rule
                    // `EpisodeNotifier` applies, so the two could disagree.
                    let allowed = EpisodeNotifier.mayPost(now)
                    listening.announcesNewEpisodes = allowed
                    if allowed {
                        PodcastBackgroundRefresh.schedule()
                    }
                }
            }
        )
    }

    private func checkNow() async {
        isChecking = true
        defer { isChecking = false }

        let episodes = await PodcastAutoDownloader(downloads: downloads).sweep(
            server: servers.server(providing: .podcast),
            progress: progress.knownProgress,
            autoDownload: pro.downloadsNewEpisodes()
        )
        if listening.announcesNewEpisodes {
            await EpisodeNotifier().announce(episodes)
        }
        // `String(localized:)`, not a plain interpolation handed to
        // `Text(_:)`: the verbatim initialiser neither localises nor reaches
        // the extractor, so this read English in every language, and the
        // hand-made plural was English only.
        lastResult = episodes.isEmpty
            ? String(localized: "Nothing new.")
            : String(localized: "Found \(episodes.count) new episodes.")
    }

    private func openSystemSettings() {
        #if canImport(UIKit)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #endif
    }
}
