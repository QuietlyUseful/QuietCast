import SwiftUI
import QuietCastCore

/// A show's downloaded episodes, or an artist's downloaded tracks.
///
/// Reached only from a multi-item `DownloadGroup` on the Downloads tab — a
/// group of one renders as a plain row there instead, so this screen only
/// ever has to justify the extra tap when there's actually something to
/// browse. Every row here is the same `DownloadRowView` the top-level list
/// uses, with the same swipe actions, context menu and offline playback.
struct DownloadGroupDetailView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(DownloadManager.self) private var downloads
    @Environment(PlaybackController.self) private var player

    /// **The key, not the group**, and the difference is not cosmetic.
    ///
    /// Taking a `DownloadGroup` meant the value had to be built by whoever
    /// pushed this screen — and the only place to build one is a live lookup
    /// over `downloads.manifests`, inside the `.navigationDestination`
    /// closure. `DownloadManager.recordProgress` reassigns that whole array on
    /// every byte of progress from *any* transfer anywhere in the app, so the
    /// closure re-ran dozens of times a second while anything was downloading
    /// and handed `NavigationStack` a different `DownloadGroup` each time.
    /// That rebuilds the destination — `@State`, `.task` and all — for reasons
    /// that have nothing to do with what is on screen. §3.28 found this once
    /// for `.collection` and fixed only that branch; this is the same fault on
    /// the other one.
    ///
    /// A `Key` is stable across every one of those reassignments, so the
    /// closure now yields an identical view value each time and SwiftUI keeps
    /// the screen it already has. The *contents* still track the downloads
    /// live, because this view observes `downloads` itself — which is the
    /// right place for that dependency, and where it should have been.
    let key: DownloadGroup.Key

    private var group: DownloadGroup? {
        DownloadGrouping.groups(from: downloads.manifests).first { $0.id == key }
    }

    var body: some View {
        if let group {
            content(for: group)
        } else {
            // Every download in the group was removed while it was open. The
            // old destination closure rendered nothing at all here, which is a
            // blank screen with a back button and no explanation.
            ContentUnavailableView(
                "Nothing here any more",
                systemImage: "arrow.down.circle",
                description: Text("These downloads have been removed.")
            )
            .background(QuietColours.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func content(for group: DownloadGroup) -> some View {
        List {
            header(for: group)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            ForEach(group.manifests) { manifest in
                DownloadRowView(
                    manifest: manifest,
                    showsSubtitle: false,
                    onPlay: { play(manifest) },
                    onRemove: { Task { await downloads.remove(manifest.id) } },
                    onToggleKeep: {
                        Task { await downloads.setKept(!manifest.isKept, for: manifest.id) }
                    },
                    onCancel: { Task { await downloads.cancel(manifest.id) } },
                    onRetry: { Task { await downloads.retry(manifest.id) } }
                )
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(QuietColours.background.ignoresSafeArea())
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func header(for group: DownloadGroup) -> some View {
        HStack(spacing: 14) {
            QuietArtwork(
                url: group.artworkURL,
                title: group.title,
                kind: group.kind,
                edge: QuietMetrics.Artwork.thumbnail(for: typeSize),
                cornerRadius: QuietMetrics.Radius.small
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(group.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Text(countAndSize(for: group))
                    .font(QuietTypography.compactItemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private func countAndSize(for group: DownloadGroup) -> String {
        let count = group.manifests.count
        let size = Self.bytes(group.downloadedBytes)
        // The same two catalogue strings the Downloads tab's own rows use,
        // rather than a second, English-only way of saying it.
        return group.kind == .music
            ? String(localized: "\(count) tracks · \(size)")
            : String(localized: "\(count) episodes · \(size)")
    }

    /// Plays straight from disk, so this works with no connection at all —
    /// the same wiring `OfflineDownloadsView.play(_:)` uses.
    private func play(_ manifest: DownloadManifest) {
        Task {
            guard let item = await downloads.offlineItem(for: manifest.id) else { return }
            player.resolveItem = { [downloads] entry in
                guard let offline = await downloads.offlineItem(for: entry.id) else {
                    throw ServerError.notFound(entry.id)
                }
                return offline
            }
            await player.play(item, as: manifest.asMediaEntry)
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
