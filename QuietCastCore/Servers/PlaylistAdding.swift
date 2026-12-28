import Foundation

/// Add to playlist, moved from iOS's `AddToPlaylistSheet` so Android's sheet
/// does the same: which playlists a track can join, joining one, and starting
/// a new one for it.
///
/// Every write goes straight to the server (`MediaServer.addToPlaylist` and
/// `createPlaylist`), so a playlist built or extended from QuietCast is the
/// same playlist Navidrome's own clients and every other Subsonic app see,
/// not a local list only this app knows about.
public enum PlaylistAdding {
    /// What adding came to, in words to say: an added track closes the sheet.
    /// How long after a change a playlist's cover is forgotten a second
    /// time: see `AppServices.renewCover`.
    static let coverSettles: Duration = .seconds(2)

    public struct Outcome: Equatable, Sendable {
        public let message: String
        public let added: Bool
        /// The playlist a New playlist made, so the screen can open it:
        /// Spotify lands you in the new, empty playlist with Add songs,
        /// rather than back on the list.
        public var playlist: MediaEntry? = nil
    }

    /// The sheet's title: "Add Heroines to".
    public static func title(for track: MediaEntry) -> String {
        CoreStrings.text("Add \(track.title) to")
    }

    /// A new playlist's name as it will be sent; empty means Create waits.
    public static func trimmedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What an empty playlist of the listener's own says, above its Add
    /// songs button (`PlaylistSongSearch`): the two ways in.
    public static var emptyPlaylistHint: String {
        CoreStrings.text("Find songs and albums here, or press and hold a song anywhere in QuietCast and choose Add to playlist.")
    }

    /// Whether an empty `playlist` gets `emptyPlaylistHint`: one the server
    /// will let the listener add to.
    public static func offersHint(for playlist: MediaEntry) -> Bool {
        playlist.role == .playlist && !playlist.isReadOnly
    }

    /// Whether the listener can rename, delete and remove songs from
    /// `playlist`: a playlist, on a server that edits them, that is not a
    /// smart one or somebody else's (`isReadOnly`). One rule for the page's
    /// menu, a row's menu and a swipe, on both platforms.
    @MainActor
    public static func canEdit(_ playlist: MediaEntry, servers: ServerStore) -> Bool {
        playlist.role == .playlist && !playlist.isReadOnly && servers.supportsPlaylistEditing(for: playlist.id.kind)
    }

    /// The rename prompt's title and its field's placeholder.
    public static var renameTitle: String { CoreStrings.text("Rename playlist") }
    public static var namePlaceholder: String { CoreStrings.text("Name") }
    /// The delete confirmation: "Delete Road trip?", what it means, and the
    /// button. Said before it happens, because there is no undo.
    public static func deleteQuestion(for playlist: MediaEntry) -> String {
        CoreStrings.text("Delete \(playlist.title)?")
    }
    public static var deleteExplanation: String {
        CoreStrings.text("It will be removed from your server, for every app that plays from it.")
    }
    public static var deleteButton: String { CoreStrings.text("Delete") }
    public static var cancelButton: String { CoreStrings.text("Cancel") }
    public static var renameButton: String { CoreStrings.text("Rename") }

    /// `tracks` with the one at `from` moved to sit at `to` (its index in
    /// the result), as a drag or Move up / Move down means it. Out of range
    /// is left as it was.
    public static func moved(_ tracks: [MediaEntry], from: Int, to: Int) -> [MediaEntry] {
        guard tracks.indices.contains(from), tracks.indices.contains(to), from != to else { return tracks }
        var tracks = tracks
        let track = tracks.remove(at: from)
        tracks.insert(track, at: to)
        return tracks
    }
}

extension ServerStore {
    /// Whether a Library list offers New playlist: Playlists, where the
    /// server can make one. It was only inside Add to playlist, which a
    /// tester never found ("no way to create a playlist", 2026-10-25).
    public func offersNewPlaylist(on filter: LibraryFilter) -> Bool {
        filter == .playlists && supportsPlaylistEditing(for: filter.kind)
    }
}

extension AppServices {
    /// The playlists `track` can join, from its own server.
    ///
    /// A smart playlist's contents are its rules' output, so there is nothing
    /// to add a track *to*: the server refuses, and offering it is a row whose
    /// only outcome is "Couldn't add to …". Same for a playlist somebody else
    /// owns. Both come back `readonly`.
    public func playlists(accepting track: MediaEntry) async throws -> [MediaEntry] {
        guard let server = servers.server(providing: track.id.kind) else { throw ServerError.notAuthenticated }
        let page = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 500))
        return page.entries.filter { !$0.isReadOnly }
    }

    /// Adds `entry` to `playlist`: a track as itself, an album as all of its
    /// tracks in order, in one request (`addToPlaylist(_:trackIDs:)`).
    public func add(_ entry: MediaEntry, to playlist: MediaEntry) async -> PlaylistAdding.Outcome {
        guard let server = servers.server(providing: entry.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't add to \(playlist.title)"), added: false)
        }
        do {
            try await server.addToPlaylist(playlist.id, trackIDs: try await trackIDs(of: entry, on: server))
            forgetPlaylistPages(playlist, on: server.id)
            renewCover(of: playlist, on: server)
            return .init(message: CoreStrings.text("Added to \(playlist.title)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't add to \(playlist.title)"), added: false)
        }
    }

    /// New Playlist: made on the server, then `entry` added to it.
    public func add(_ entry: MediaEntry, toNewPlaylistNamed name: String) async -> PlaylistAdding.Outcome {
        let name = PlaylistAdding.trimmedName(name)
        guard !name.isEmpty, let server = servers.server(providing: entry.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't create \(name)"), added: false)
        }
        do {
            let playlist = try await server.createPlaylist(name: name)
            try await server.addToPlaylist(playlist.id, trackIDs: try await trackIDs(of: entry, on: server))
            forgetPlaylistPages(playlist, on: server.id)
            renewCover(of: playlist, on: server)
            return .init(message: CoreStrings.text("Added to \(name)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't create \(name)"), added: false)
        }
    }

    /// What goes into the playlist for `entry`: an album's tracks, fetched;
    /// a track, itself. An album with nothing playable is an error, not a
    /// silent "Added".
    private func trackIDs(of entry: MediaEntry, on server: any MediaServer) async throws -> [MediaID] {
        guard entry.role == .album else { return [entry.id] }
        let page = try await server.browse(BrowseRequest(target: .album(id: entry.id.remoteID), offset: 0, limit: 500))
        let ids = page.entries.filter(\.isPlayable).map(\.id)
        guard !ids.isEmpty else { throw ServerError.notSupported(capability: "an album with no tracks") }
        return ids
    }

    /// Rename, from the playlist's page. `added` is whether it was renamed.
    public func rename(_ playlist: MediaEntry, to name: String) async -> PlaylistAdding.Outcome {
        let name = PlaylistAdding.trimmedName(name)
        guard !name.isEmpty, let server = servers.server(providing: playlist.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't rename \(playlist.title)"), added: false)
        }
        do {
            try await server.renamePlaylist(playlist.id, to: name)
            forgetPlaylistPages(playlist, on: server.id)
            return .init(message: CoreStrings.text("Renamed to \(name)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't rename \(playlist.title)"), added: false)
        }
    }

    /// Delete, once confirmed. `added` is whether it is gone, and the page
    /// showing it closes on true.
    public func delete(_ playlist: MediaEntry) async -> PlaylistAdding.Outcome {
        guard let server = servers.server(providing: playlist.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't delete \(playlist.title)"), added: false)
        }
        do {
            try await server.deletePlaylist(playlist.id)
            forgetPlaylistPages(playlist, on: server.id)
            return .init(message: CoreStrings.text("Deleted \(playlist.title)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't delete \(playlist.title)"), added: false)
        }
    }

    /// Sends a playlist's new order, whole (`MediaServer.replacePlaylist`):
    /// Subsonic has no move call. `added` is whether the server took it.
    public func reorder(_ playlist: MediaEntry, to tracks: [MediaEntry]) async -> PlaylistAdding.Outcome {
        guard let server = servers.server(providing: playlist.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't reorder \(playlist.title)"), added: false)
        }
        do {
            try await server.replacePlaylist(playlist.id, with: tracks.map(\.id))
            forgetPlaylistPages(playlist, on: server.id)
            renewCover(of: playlist, on: server)
            return .init(message: CoreStrings.text("Reordered \(playlist.title)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't reorder \(playlist.title)"), added: false)
        }
    }

    /// Removes the song at `index` of `playlist`: the position, never the
    /// id, since a playlist can hold a track twice. `track` is what the
    /// caller believes is there, for the words. `added` is whether it went.
    public func remove(_ track: MediaEntry, at index: Int, from playlist: MediaEntry) async -> PlaylistAdding.Outcome {
        guard let server = servers.server(providing: playlist.id.kind) else {
            return .init(message: CoreStrings.text("Couldn't remove \(track.title)"), added: false)
        }
        do {
            try await server.removeFromPlaylist(playlist.id, songIndex: index)
            forgetPlaylistPages(playlist, on: server.id)
            renewCover(of: playlist, on: server)
            return .init(message: CoreStrings.text("Removed \(track.title)"), added: true)
        } catch {
            return .init(message: CoreStrings.text("Couldn't remove \(track.title)"), added: false)
        }
    }

    /// New playlist, from the Library: made on the server, empty. `added`
    /// is whether it was made.
    public func createPlaylist(named name: String) async -> PlaylistAdding.Outcome {
        let name = PlaylistAdding.trimmedName(name)
        guard !name.isEmpty, let server = servers.server(providing: .music) else {
            return .init(message: CoreStrings.text("Couldn't create \(name)"), added: false)
        }
        do {
            let playlist = try await server.createPlaylist(name: name)
            forgetPlaylistPages(playlist, on: server.id)
            return .init(message: CoreStrings.text("Created \(name)"), added: true, playlist: playlist)
        } catch {
            return .init(message: CoreStrings.text("Couldn't create \(name)"), added: false)
        }
    }

    /// Has the playlist's cover fetched again, wherever it is drawn: its
    /// songs changed, and the server makes the cover from them.
    ///
    /// **Twice, a moment apart.** Navidrome 0.66 answered the first request
    /// after a change with the picture from before it and the next with the
    /// new one, under the same name both times (the public demo server,
    /// 2026-12-27: blank disc, blank disc, the album's cover). Forgotten
    /// once, the cache would keep the old picture it had just been handed
    /// again. Nothing waits on it.
    private func renewCover(of playlist: MediaEntry, on server: any MediaServer) {
        guard case let .remote(id) = playlist.artwork else { return }
        let covers = ArtworkStore.shared
        Task {
            guard let url = try? await server.artworkURL(for: id, size: 420) else { return }
            await covers.forget(like: url)
            try? await Task.sleep(for: PlaylistAdding.coverSettles)
            await covers.forget(like: url)
        }
    }

    /// Drops the pages the change just made wrong: the playlist list (its
    /// track count changed) and the playlist itself, if it is cached. Nothing
    /// waits on it.
    private func forgetPlaylistPages(_ playlist: MediaEntry, on serverID: UUID) {
        let cache = LibraryCache()
        Task {
            await cache.remove(forKey: LibraryCache.key(serverID: serverID, target: .playlists))
            await cache.remove(forKey: LibraryCache.key(serverID: serverID, target: .playlist(id: playlist.id.remoteID)))
        }
    }
}
