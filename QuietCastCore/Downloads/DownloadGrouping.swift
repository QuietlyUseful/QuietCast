import Foundation

/// One show, one artist, or — for anything that doesn't group — one
/// audiobook, shown as a single row on the Downloads tab.
public struct DownloadGroup: Identifiable, Hashable {
    public enum Key: Hashable {
        case show(remoteID: String)
        /// A playlist or album's own id — see `DownloadManifest.groupID`.
        /// Preferred over `artist` whenever a track carries one, since a
        /// cast recording or various-artists compilation credits a
        /// different combination of names per track and would otherwise
        /// scatter across near-singleton `artist` groups instead of one row.
        case album(remoteID: String)
        case artist(name: String)
        /// Its own group of exactly one — every audiobook, and any music
        /// track with no artist to group by.
        case ungrouped(MediaID)
    }

    public let id: Key
    public let kind: MediaKind
    public let title: String
    /// The group's cover, taken from its first manifest — a file on this
    /// device when one has been downloaded, and the remote URL otherwise.
    /// See `DownloadManifest.artwork`.
    public let artwork: ArtworkRef

    /// The same cover as a plain URL, which is what `ArtworkImage` takes. A
    /// `.local` file URL and a `.url` are drawn identically; only the
    /// provenance differs.
    public var artworkURL: URL? {
        switch artwork {
        case let .url(url), let .local(url): url
        case .remote, .none: nil
        }
    }
    /// Newest-first, the same ordering the group itself is placed in.
    public let manifests: [DownloadManifest]

    /// Total bytes across every manifest in the group — what a "3 episodes ·
    /// 420 MB" line under a show or artist's name is built from.
    public var downloadedBytes: Int64 {
        manifests.reduce(0) { $0 + $1.downloadedBytes }
    }

    /// This group's own album or playlist, as a `MediaEntry` — lets a tap on
    /// the Downloads tab open the exact same `CollectionDetailView` the
    /// Library uses, rather than a second, differently-designed album screen
    /// for the same content. `.album`'s `remoteID` **is** the real album or
    /// playlist's own id on the server — captured once, in
    /// `CollectionDetailView.musicGroupID`, from the collection screen the
    /// download was started from — so this is not a guess at an id, it is
    /// the id.
    ///
    /// `nil` for everything else, deliberately: `.show` already opens its own
    /// screen for podcasts, and `.artist`/`.ungrouped` describe a bucket of
    /// separately-downloaded tracks with no real collection behind them to
    /// open — an artist page is not a stable download identity, which is the
    /// same reasoning `CollectionDetailView.musicGroupID` itself is built on.
    public var asCollectionEntry: MediaEntry? {
        guard case let .album(remoteID) = id, let first = manifests.first else { return nil }
        return MediaEntry(
            id: MediaID(serverID: first.id.serverID, kind: .music, remoteID: remoteID),
            role: first.groupIsPlaylist ? .playlist : .album,
            title: title,
            artwork: artwork
        )
    }
}

/// How completed downloads are grouped for browsing on the Downloads tab.
///
/// Deliberately only ever meant to be called with `.completed` manifests — a
/// download still in flight or one that failed needs to stay visible on its
/// own, which is why `OfflineDownloadsView` keeps its "Downloading" and
/// "Needs attention" sections flat and ungrouped rather than routing them
/// through this.
public enum DownloadGrouping {
    /// Podcasts group by show — `id.remoteID` is the show's own item id, an
    /// exact match, unlike text. Music groups by `groupID` when a track
    /// carries one — the playlist or album it was downloaded through — and
    /// otherwise falls back to `subtitle`, the artist name captured at
    /// download time, for a track downloaded on its own with no such
    /// context. Audiobooks never group: one manifest already is one whole
    /// book.
    public static func groups(from manifests: [DownloadManifest]) -> [DownloadGroup] {
        var order: [DownloadGroup.Key] = []
        var buckets: [DownloadGroup.Key: [DownloadManifest]] = [:]

        for manifest in manifests {
            let key = groupKey(for: manifest)
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(manifest)
        }

        let groups = order.compactMap { key -> DownloadGroup? in
            guard let bucket = buckets[key], let newest = bucket.max(by: { sortDate($0) < sortDate($1) })
            else { return nil }
            // An album or playlist orders by track position, not by when each
            // track's transfer happened to finish — downloads for a whole
            // album are queued in the right order but run concurrently, so
            // completion order scrambles it. Every other group (a show's
            // episodes, an artist's loose tracks) has no such position to
            // fall back on and keeps the newest-first order it always had.
            let sorted: [DownloadManifest]
            if case .album = key {
                sorted = bucket.sorted(by: trackOrder)
            } else {
                sorted = bucket.sorted { sortDate($0) > sortDate($1) }
            }
            return DownloadGroup(
                id: key,
                kind: newest.id.kind,
                title: title(for: key, newest: newest),
                artwork: sorted.first?.artwork ?? .none,
                manifests: sorted
            )
        }

        // Newest-first by the same rule `OfflineLibrary.shelves` uses, so a
        // group's place in the list agrees with where its most recent
        // manifest would have sorted on its own.
        return groups.sorted { sortDate($0.manifests[0]) > sortDate($1.manifests[0]) }
    }

    private static func groupKey(for manifest: DownloadManifest) -> DownloadGroup.Key {
        switch manifest.id.kind {
        case .podcast:
            .show(remoteID: manifest.id.remoteID)
        case .music:
            if let groupID = manifest.groupID, !groupID.isEmpty {
                .album(remoteID: groupID)
            } else if let artist = manifest.subtitle, !artist.isEmpty {
                .artist(name: artist)
            } else {
                .ungrouped(manifest.id)
            }
        case .audiobook:
            .ungrouped(manifest.id)
        }
    }

    private static func title(for key: DownloadGroup.Key, newest: DownloadManifest) -> String {
        switch key {
        // The show's own name, not the episode's — that's the whole point of
        // the group header. Falls back to the episode's title only for a
        // manifest saved before the show name was captured correctly.
        case .show: newest.subtitle ?? newest.title
        case .album: newest.groupTitle ?? newest.subtitle ?? newest.title
        case .artist(let name): name
        case .ungrouped: newest.title
        }
    }

    private static func sortDate(_ manifest: DownloadManifest) -> Date {
        manifest.completedAt ?? manifest.pinnedAt
    }

    /// Track position first; a manifest with none (downloaded before this was
    /// captured, or downloaded some other way) falls to the end, ordered
    /// among itself by when it was queued rather than left in whatever order
    /// the dictionary happened to bucket it.
    private static func trackOrder(_ lhs: DownloadManifest, _ rhs: DownloadManifest) -> Bool {
        switch (lhs.groupIndex, rhs.groupIndex) {
        case let (l?, r?): return l < r
        case (nil, nil): return sortDate(lhs) < sortDate(rhs)
        case (nil, _): return false
        case (_, nil): return true
        }
    }
}

// MARK: - Where a group belongs on the Downloads screen

extension DownloadGroup {
    /// Members whose every part is on the device.
    public var completedCount: Int {
        manifests.filter { if case .completed = $0.state { true } else { false } }.count
    }

    /// Whether anything in the group is still queued or transferring.
    public var isTransferring: Bool {
        manifests.contains {
            switch $0.state {
            case .queued, .downloading: true
            case .completed, .partial, .failed: false
            }
        }
    }

    /// Whether anything in the group failed or stopped short.
    public var needsAttention: Bool {
        manifests.contains {
            switch $0.state {
            case .failed, .partial: true
            case .queued, .downloading, .completed: false
            }
        }
    }

    /// How far the group as a whole has got, 0 to 1: each member counts
    /// equally, a finished one as 1 and one in flight by its own fraction.
    public var fractionCompleted: Double {
        guard !manifests.isEmpty else { return 0 }
        let total = manifests.reduce(0.0) { sum, manifest in
            switch manifest.state {
            case .completed: sum + 1
            case let .downloading(fraction): sum + fraction
            case .queued, .partial, .failed: sum
            }
        }
        return total / Double(manifests.count)
    }
}

/// The Downloads screen's sections, decided per group rather than per file.
///
/// **The fault this replaces.** The screen put every in-flight manifest in
/// "Downloading" as its own row and grouped only what had finished, so a
/// 74-track playlist appeared as 74 separate tracks until the last one landed,
/// and only then collapsed into one "Musicals" row. What was downloaded was
/// one playlist; what the screen showed was its files. Grouping first and
/// sorting groups into sections keeps the thing the listener chose as the thing
/// they see, whatever state its members are in.
public struct DownloadSections: Equatable {
    /// Groups with anything still queued or transferring.
    public var downloading: [DownloadGroup] = []
    /// Groups with nothing transferring and something failed or short.
    public var needsAttention: [DownloadGroup] = []
    /// Everything else, which is to say complete, by kind.
    public var complete: [(kind: MediaKind, groups: [DownloadGroup])] = []

    public init(manifests: [DownloadManifest]) {
        var complete: [DownloadGroup] = []
        for group in DownloadGrouping.groups(from: manifests) {
            if group.isTransferring {
                downloading.append(group)
            } else if group.needsAttention {
                needsAttention.append(group)
            } else {
                complete.append(group)
            }
        }
        self.complete = MediaKind.allCases.compactMap { kind in
            let matches = complete.filter { $0.kind == kind }
            return matches.isEmpty ? nil : (kind, matches)
        }
    }

    public static func == (lhs: DownloadSections, rhs: DownloadSections) -> Bool {
        lhs.downloading == rhs.downloading
            && lhs.needsAttention == rhs.needsAttention
            && lhs.complete.map(\.kind) == rhs.complete.map(\.kind)
            && lhs.complete.map(\.groups) == rhs.complete.map(\.groups)
    }
}
