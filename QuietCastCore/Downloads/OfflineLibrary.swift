import Foundation

extension MediaKind {
    /// The role a download takes when there is no server left to describe it.
    ///
    /// A download is always one playable leaf — a track, a whole book, or one
    /// episode — never a container: `LibraryView.toggleDownload` downloads an
    /// album's tracks individually rather than the album itself. So the mapping
    /// is total, unlike the general kind → role relationship a live browse has.
    public var offlineRole: MediaEntry.Role {
        switch self {
        case .music: .track
        case .audiobook: .book
        case .podcast: .episode
        }
    }
}

extension DownloadManifest {
    /// How this download is shown when nothing can be reached to describe it
    /// properly. Home and the Library both draw `MediaEntry` rows, and this is
    /// the one place that knows how to make one out of a manifest alone — using
    /// `DownloadManifest.artwork`, which prefers the cover file on disk and
    /// falls back to the URL captured at download time, rather than `.remote`,
    /// which would send the row straight back to a server that may not answer.
    public var asMediaEntry: MediaEntry {
        MediaEntry(
            id: id,
            role: id.kind.offlineRole,
            title: title,
            subtitle: subtitle,
            artwork: artwork
        )
    }
}

/// What Home and the Library fall back to showing when no server is reachable.
///
/// Both screens gate their whole content on `isConnected`, which is right for
/// deciding what can be *browsed* — a server that is not answering cannot say
/// what albums exist — but wrong for deciding what can be *shown*. A download
/// needs no server at all, so a listener offline with a full book already on
/// the device used to see exactly the "Nothing connected" a first launch does,
/// over content that was sitting right there.
public enum OfflineLibrary {
    /// Playable downloads, newest-completed first, grouped by kind.
    ///
    /// Anything with audio on the device is offered. A book missing a file
    /// plays the parts it has (§3.90), and its row says how many are here.
    public static func shelves(
        from manifests: [DownloadManifest]
    ) -> [(kind: MediaKind, entries: [MediaEntry])] {
        let playable = manifests
            .filter(\.hasAudioOnDevice)
            .sorted { ($0.completedAt ?? $0.pinnedAt) > ($1.completedAt ?? $1.pinnedAt) }

        return MediaKind.allCases.compactMap { kind in
            let entries = playable.filter { $0.id.kind == kind }.map(\.asMediaEntry)
            return entries.isEmpty ? nil : (kind, entries)
        }
    }

    /// What Search falls back to with no server to ask: downloaded items whose
    /// title or subtitle contains the query, grouped the same way `shelves`
    /// groups everything else.
    ///
    /// Substring rather than anything fancier — a server-side search can afford
    /// to be clever about a whole library; this is filtering, at most, a few
    /// dozen items already on the device, and matching what someone typed
    /// against what they can see is the entire job.
    /// A specific album or playlist's downloaded tracks, in play order, with
    /// no server involved — what `CollectionDetailView` falls back to when a
    /// listener opens an album they already have fully on the device and the
    /// server cannot be reached to say what track order it should be. `nil`
    /// is not a valid answer here the way it is for a general shelf: an
    /// album screen with nothing to show still needs a caller that knows to
    /// fall further back to an error, so this returns an empty array rather
    /// than making that decision itself.
    ///
    /// Ordered by `DownloadManifest.groupIndex` — the position captured when
    /// each track was queued — because `completedAt` reflects whichever
    /// track's transfer happened to land first, not the album's actual
    /// order. A manifest downloaded before `groupIndex` existed, or some
    /// other way, sorts after every manifest that has one.
    public static func children(
        ofGroupID groupID: String,
        in manifests: [DownloadManifest]
    ) -> [MediaEntry] {
        manifests
            .filter { $0.groupID == groupID && $0.hasAudioOnDevice }
            .sorted { lhs, rhs in
                switch (lhs.groupIndex, rhs.groupIndex) {
                case let (l?, r?): return l < r
                case (nil, nil): return (lhs.completedAt ?? lhs.pinnedAt) < (rhs.completedAt ?? rhs.pinnedAt)
                case (nil, _): return false
                case (_, nil): return true
                }
            }
            .map(\.asMediaEntry)
    }

    public static func search(
        _ query: String,
        in manifests: [DownloadManifest]
    ) -> [(kind: MediaKind, entries: [MediaEntry])] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }

        let matching = manifests.filter { manifest in
            manifest.title.localizedCaseInsensitiveContains(needle)
                || (manifest.subtitle?.localizedCaseInsensitiveContains(needle) ?? false)
        }
        return shelves(from: matching)
    }
}

/// What a screen that browses shows when no server answers, moved out of
/// iOS's Library and Search so Android's say the same: **what is on the
/// device first**, then which of two dead ends this is. "Nothing connected"
/// to someone whose server merely is not answering reads as an invitation to
/// set it up again, and it hid the downloads sitting on the device.
public enum NoServerContent: Equatable, Sendable {
    /// Downloads to offer, by kind (`OfflineLibrary.shelves`).
    case downloads
    /// A server is set up, and is not answering.
    case unreachable
    /// No server has been set up.
    case nothingConnected

    public init(manifests: [DownloadManifest], hasAnyServer: Bool) {
        if manifests.contains(where: \.hasAudioOnDevice) {
            self = .downloads
        } else {
            self = hasAnyServer ? .unreachable : .nothingConnected
        }
    }
}

/// Search with no server to ask: the downloads, filtered by the same field.
/// Search is the one screen whose whole purpose needs a server, so this is a
/// different source, not a differently worded dead end.
public enum OfflineSearchState: Equatable, Sendable {
    /// Nothing typed, and downloads to search.
    case ready
    /// Nothing typed, and nothing on the device: `NoServerContent`'s dead ends.
    case unreachable
    case nothingConnected
    /// Shorter than a server would be asked (`SearchStore.minimumLength`).
    case tooShort
    case nothingFound
    /// `OfflineLibrary.search` has something.
    case found

    public init(query: String, manifests: [DownloadManifest], hasAnyServer: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            switch NoServerContent(manifests: manifests, hasAnyServer: hasAnyServer) {
            case .downloads: self = .ready
            case .unreachable: self = .unreachable
            case .nothingConnected: self = .nothingConnected
            }
        } else if trimmed.count < SearchStore.minimumLength {
            self = .tooShort
        } else {
            self = OfflineLibrary.search(trimmed, in: manifests).isEmpty ? .nothingFound : .found
        }
    }
}
