import SwiftUI
import QuietCastCore

/// Download preferences.
struct DownloadSettingsView: View {
    @Environment(DownloadManager.self) private var downloads
    @Environment(ProStore.self) private var pro
    @AppStorage(PreferenceKey.keepsNextListen) private var keepsNext = false
    @State private var showingPro = false
    @AppStorage(PreferenceKey.downloadsAllowCellular) private var allowsCellular = false
    @AppStorage(PreferenceKey.downloadQuality) private var quality = DownloadQuality.original.rawValue
    @AppStorage(PreferenceKey.downloadStorageLimit) private var storageLimit = DownloadStorageLimit.unlimited.rawValue

    var body: some View {
        List {
            Section {
                Toggle("Keep what's next downloaded", isOn: keepsNextBinding)
                if !pro.isUnlocked(.automaticDownloads) {
                    Button("Part of QuietCast Pro") { showingPro = true }
                        .font(QuietTypography.caption)
                }
            } header: {
                Text("Up next")
            } footer: {
                Text("The book and the episode you are part way through, the next two episodes of that show, and the next book in the series as you near the end. Anything you remove is not downloaded again.")
            }

            Section {
                Toggle("Download over mobile data", isOn: cellularBinding)
            } header: {
                Text("Network")
            } footer: {
                Text("Off by default. An audiobook can be several hundred megabytes, and downloads happen in the background where you would not see the usage until afterwards.")
            }

            Section {
                Picker("Quality", selection: qualityBinding) {
                    ForEach(DownloadQuality.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Text(selectedQuality.detail)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
            } header: {
                Text("Quality")
            } footer: {
                // Saying this plainly beats a setting that appears to do nothing
                // for two thirds of the library.
                Text("Applies to music. Audiobookshelf sends the original file for books and podcasts whatever is asked, so they always download at full quality.")
            }

            Section {
                Picker("Keep downloads under", selection: storageLimitBinding) {
                    ForEach(DownloadStorageLimit.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
            } header: {
                Text("Storage")
            } footer: {
                Text("When downloads pass the limit, the ones you finished longest ago are removed first. Anything you are part way through, anything playing, and anything marked Keep is left alone.")
            }

            // Podcast auto-download moved to Settings → Podcasts, beside the
            // new-episode notifications. They are answered by one sweep of the
            // server, and having them on two screens invited two sweeps with two
            // ideas of what "new" means.
            //
            // Its footer here also claimed episodes were "fetched when the app
            // opens", which was not true: `sweep` had exactly one caller — the
            // button that used to be on this screen — so it only ran while
            // someone was looking at it.

            Section {
                LabeledContent("Downloaded", value: "\(downloads.manifests.count)")
                LabeledContent("Storage used", value: Self.bytes(downloads.bytesOnDisk))
            } header: {
                Text("On this device")
            } footer: {
                Text("Downloads live outside your iCloud backup — the audio is already on a server you own.")
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(QuietColours.background.ignoresSafeArea())
        .task { await downloads.refresh() }
        .sheet(isPresented: $showingPro) { ProSheet(reason: .automaticDownloads) }
    }

    /// Writes through to the manager, which applies it to each download
    /// *request* from here on. It emphatically does **not** rebuild its session
    /// to do so — that is what made this switch a no-op that also killed
    /// downloads for the rest of the process. See `DownloadManager.makeSession`.
    // Each writes its preference and applies it: `DownloadPreferences`,
    // Core's, which Android's screen uses too.
    private var preferences: DownloadPreferences { DownloadPreferences(downloads: downloads) }

    /// As the new-episodes switch: on only where Pro lets it do something.
    private var keepsNextBinding: Binding<Bool> {
        Binding(
            get: { keepsNext && pro.isUnlocked(.automaticDownloads) },
            set: { wantsIt in
                guard preferences.setKeepsNextListen(wantsIt, pro: pro) else { showingPro = true; return }
                keepsNext = wantsIt
                if wantsIt { Task { await AppServices.shared.keepNextListen() } }
            }
        )
    }

    private var cellularBinding: Binding<Bool> {
        Binding(
            get: { allowsCellular },
            set: { newValue in
                allowsCellular = newValue
                Task { await preferences.setAllowsCellular(newValue) }
            }
        )
    }

    private var selectedQuality: DownloadQuality {
        DownloadQuality(rawValue: quality) ?? .original
    }

    private var qualityBinding: Binding<DownloadQuality> {
        Binding(
            get: { selectedQuality },
            set: { newValue in
                quality = newValue.rawValue
                preferences.setQuality(newValue)
            }
        )
    }

    /// Applied immediately, so choosing a smaller limit tidies up now rather
    /// than at some unexplained later moment.
    private var storageLimitBinding: Binding<DownloadStorageLimit> {
        Binding(
            get: { DownloadStorageLimit(rawValue: storageLimit) ?? .unlimited },
            set: { newValue in
                storageLimit = newValue.rawValue
                Task { await preferences.setStorageLimit(newValue) }
            }
        )
    }

    private static func bytes(_ count: Int64) -> String {
        SettingsSummary.bytes(count)
    }
}
