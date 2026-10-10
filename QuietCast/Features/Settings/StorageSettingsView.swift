import SwiftUI
import QuietCastCore

/// Storage used by downloads.
///
/// Reads the download manager. The previous version read the RSS-era store,
/// which is why it reported fifty-one episodes totalling a few hundred bytes —
/// two unrelated numbers from a system no longer in use.
struct StorageSettingsView: View {
    @Environment(DownloadManager.self) private var downloads
    /// Own state, not a binding shared with `SettingsRootView`.
    ///
    /// It used to be — the root passed this in so it could raise its own,
    /// differently-worded `.confirmationDialog` on the same boolean. Two
    /// dialogs attached to one piece of state at two different points in the
    /// view hierarchy is the `.sheet(isPresented:)` stacking trap wearing a
    /// different hat: tapping "Remove all downloads" here set the flag, both
    /// dialogs raced to react to it, and what a listener saw was the sheet
    /// opening and closing in the same breath. The root's copy had no button
    /// of its own that ever set the flag — it only existed because this
    /// screen's binding fed it — so it was never anything but the second
    /// half of the conflict.
    @State private var showingDeleteAllConfirmation = false
    @State private var showingReclaimConfirmation = false
    /// The size and count of `LibraryCache`, read once when the screen appears.
    ///
    /// Not observed: the cache is a directory of files written by background
    /// refreshes, not `@Observable` state, and a row that redrew every time a
    /// browse page landed would be a distraction rather than information.
    @State private var cachedLibraryBytes: Int64 = 0
    @State private var cachedLibraryPages = 0

    var body: some View {
        List {
            Section {
                LabeledContent("Downloads", value: "\(downloads.manifests.count)")
                LabeledContent("Storage used", value: Self.bytes(downloads.bytesOnDisk))
                LabeledContent("In progress", value: "\(activeCount)")
                if incompleteCount > 0 {
                    LabeledContent("Incomplete", value: "\(incompleteCount)")
                        .foregroundStyle(QuietColours.warning)
                }
            } header: {
                Text("On this device")
            } footer: {
                Text("Downloads are stored outside your iCloud backup — the audio is already on a server you own.")
            }

            if incompleteCount > 0 {
                Section {
                    ForEach(incompleteManifests) { manifest in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(manifest.title)
                                .font(QuietTypography.itemTitle)
                                .foregroundStyle(QuietColours.textPrimary)
                                .lineLimit(1)
                            Text(reason(for: manifest))
                                .font(QuietTypography.compactItemSubtitle)
                                .foregroundStyle(QuietColours.warning)
                                .lineLimit(2)
                        }
                    }
                } header: {
                    Text("Needs attention")
                } footer: {
                    Text("These will not play offline. Open one from Downloads to try again.")
                }
            }

            // Audio left behind by a bug in an earlier build, which named each
            // download's folder with a hash that changed every launch. It cannot
            // be matched back to an episode, so it is offered as space to
            // reclaim rather than quietly deleted.
            if downloads.orphanedBytes > 0 {
                Section {
                    LabeledContent("Unidentifiable files", value: Self.bytes(downloads.orphanedBytes))
                    Button("Free \(Self.bytes(downloads.orphanedBytes))", role: .destructive) {
                        showingReclaimConfirmation = true
                    }
                } header: {
                    Text("Recoverable space")
                } footer: {
                    Text("Downloaded audio from an earlier version that can no longer be matched to an episode. Deleting it frees the space; anything you still want will download again.")
                }
            }

            // **The affordance for "my library changed and this is showing me
            // yesterday's".** `LibraryCache` keeps a browse page for an hour by
            // default, and for far longer than that in practice: the staleness
            // check only runs when something asks for the page, so a section
            // nobody opens is never refreshed and never evicted. Pull to
            // refresh on Home and Library forces past it — but only for the
            // one target on screen, which is no help to somebody who has just
            // added two hundred albums.
            Section {
                LabeledContent("Cached library", value: Self.bytes(cachedLibraryBytes))
                Button("Clear cached library") {
                    Task {
                        await LibraryCache().removeAll()
                        await readCacheSize()
                    }
                }
                .disabled(cachedLibraryPages == 0)
            } header: {
                Text("Library")
            } footer: {
                Text("Album, book and playlist listings kept so the app opens instantly. Clearing them makes the next visit to each section fetch from your server again. Nothing you have downloaded is affected.")
            }

            Section {
                Button("Remove all downloads", role: .destructive) {
                    showingDeleteAllConfirmation = true
                }
                .disabled(downloads.manifests.isEmpty)
            }
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(QuietColours.background.ignoresSafeArea())
        .task {
            await downloads.refresh()
            await readCacheSize()
        }
        .confirmationDialog(
            "Remove all downloads?",
            isPresented: $showingDeleteAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove all", role: .destructive) {
                Task { await downloads.removeAll() }
            }
        } message: {
            Text("This frees \(Self.bytes(downloads.bytesOnDisk)). Everything stays on your server.")
        }
        .confirmationDialog(
            "Delete unidentifiable files?",
            isPresented: $showingReclaimConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await downloads.reclaimOrphanedFiles() }
            }
        } message: {
            Text("Frees \(Self.bytes(downloads.orphanedBytes)). Your downloads and everything on your server are untouched.")
        }
    }

    /// **Not `role: .destructive`, unlike every other button on this screen.**
    /// The others delete audio that has to be fetched again over a connection
    /// the listener may not have; this drops a listing that costs one request
    /// to rebuild. Colouring it red would put it in the same class as "Remove
    /// all downloads", which is the one thing on this screen somebody should
    /// hesitate over.
    private func readCacheSize() async {
        let cache = LibraryCache()
        cachedLibraryBytes = await cache.bytesOnDisk()
        cachedLibraryPages = await cache.pageCount()
    }

    private var activeCount: Int {
        downloads.manifests.filter {
            switch $0.state {
            case .queued, .downloading: true
            default: false
            }
        }.count
    }

    private var incompleteManifests: [DownloadManifest] {
        downloads.manifests.filter {
            switch $0.state {
            case .partial, .failed: true
            default: false
            }
        }
    }

    private var incompleteCount: Int { incompleteManifests.count }

    private func reason(for manifest: DownloadManifest) -> String {
        switch manifest.state {
        case let .failed(reason): reason
        case let .partial(completed, total): String(localized: "\(completed) of \(total) files downloaded")
        default: ""
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
