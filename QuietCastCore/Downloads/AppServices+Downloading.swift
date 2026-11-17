import Foundation

/// Starting and removing downloads from a page: moved from iOS's
/// `CollectionDetailView` so Android's pages do the same. What may start, and
/// what counts as already here, were `DownloadManager`'s already.
extension AppServices {

    /// What a page's tracks are filed under, so they group as the album or
    /// playlist they came from. Only an album or a playlist is a group worth
    /// keeping: an artist's tracks may span many albums, and every other kind
    /// either is not music or groups another way.
    nonisolated public static func downloadGroup(for parent: MediaEntry) -> (id: String, title: String)? {
        guard parent.id.kind == .music, parent.role == .album || parent.role == .playlist else { return nil }
        return (parent.id.remoteID, parent.title)
    }

    /// An album's or playlist's tracks already on the device, in play order,
    /// with no server involved: what its page shows at once, before the
    /// server has answered, and keeps when it does not. A listener with no
    /// signal should see the album they have, not a spinner over it.
    public func downloadedChildren(of parent: MediaEntry) -> [MediaEntry] {
        guard let group = Self.downloadGroup(for: parent) else { return [] }
        return OfflineLibrary.children(ofGroupID: group.id, in: downloads.manifests)
    }

    /// Download all on a page: the whole list in its own order, unfiltered,
    /// since `download(entries:)` skips what is already here and so keeps
    /// each track's place on the record.
    public func downloadAll(of parent: MediaEntry, children: [MediaEntry]) async -> DownloadRequestOutcome {
        guard let server = servers.server(providing: parent.id.kind) else { return .unreachable }
        let group = Self.downloadGroup(for: parent)
        let result = await downloads.download(
            entries: children.filter(\.isPlayable),
            groupID: group?.id,
            groupTitle: group?.title,
            groupIsPlaylist: parent.role == .playlist
        ) { entry in
            try? await server.downloadItem(for: entry)
        }
        return result.outcome
    }

    /// One track on a page, or a book or an episode on its own: removed when
    /// it is here, downloaded when it is not. Removing is local and never
    /// waits on a server.
    public func toggleDownload(_ entry: MediaEntry, in parent: MediaEntry? = nil, children: [MediaEntry] = []) async -> DownloadRequestOutcome {
        let group = parent.flatMap(Self.downloadGroup)
        let playable = children.filter(\.isPlayable)
        return await downloads.toggle(
            entry,
            groupID: group?.id,
            groupTitle: group?.title,
            groupIndex: playable.firstIndex(of: entry),
            groupIsPlaylist: parent?.role == .playlist,
            children: { [] },
            resolve: { [servers] entry in
                guard let server = servers.server(providing: entry.id.kind) else { throw ServerError.notAuthenticated }
                return try await server.downloadItem(for: entry)
            }
        )
    }
}

extension DownloadRequestOutcome {
    /// What a Download tap did, in words, the same on every screen; nil for
    /// `needsPro`, whose answer is the paywall, not a sentence. A free
    /// listener sees the trial used as it is used (1.1).
    @MainActor
    public func message(freeDownloadsLeft: Int?) -> String? {
        switch self {
        case .removed:
            return CoreStrings.text("Download removed")
        case .queued:
            switch freeDownloadsLeft {
            case nil: return CoreStrings.text("Downloading")
            case 0: return CoreStrings.text("Downloading. That was your last free download.")
            case let left?: return CoreStrings.text("Downloading. \(left) free downloads left")
            }
        case .nothingNeeded:
            return CoreStrings.text("Already downloaded")
        case .unreachable:
            return CoreStrings.text("Can't reach your server")
        case .needsPro:
            return nil
        }
    }

    /// Whether the message reports something that went wrong.
    public var isFailure: Bool { self == .unreachable }
}
