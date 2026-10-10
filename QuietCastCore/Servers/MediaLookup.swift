import Foundation

/// Finds something to play from a spoken or typed name, and works out what
/// playing it means. What Siri's "play <X> in QuietCast" stands on (Phase 4).
///
/// In Core so the ranking and the expansion are tested without Siri, a screen
/// or a server: the intents in the app target only hand over a string and act
/// on the answer.
public enum MediaLookup {

    /// What can be asked for by name. Authors and series are left out: "play
    /// Terry Pratchett" is too broad to guess well, and a book from them is one
    /// search away.
    static let findableRoles: Set<MediaEntry.Role> = [.album, .playlist, .artist, .track, .book, .podcast, .episode]

    /// Best matches for `query`, across every connected server, best first.
    ///
    /// Downloads answer when no server does, so "play the book I downloaded"
    /// works on a plane.
    public static func find(
        _ query: String,
        servers: [MediaKind: any MediaServer],
        downloads: [DownloadManifest],
        limit: Int = 20
    ) async -> [MediaEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        let found = await withTaskGroup(of: [MediaEntry].self) { group in
            for (kind, server) in servers {
                group.addTask {
                    (try? await server.search(trimmed, scope: .kind(kind)).entries) ?? []
                }
            }
            var all: [MediaEntry] = []
            for await entries in group { all += entries }
            return all
        }
        let candidates = found.isEmpty
            ? OfflineLibrary.search(trimmed, in: downloads).flatMap(\.entries)
            : found
        return rank(candidates, query: trimmed, limit: limit)
    }

    /// Findable entries only, each once, best match first.
    static func rank(_ entries: [MediaEntry], query: String, limit: Int) -> [MediaEntry] {
        let needle = SearchLayout.normalised(query)
        var seen = Set<MediaID>()
        return entries.enumerated()
            .filter { findableRoles.contains($0.element.role) && seen.insert($0.element.id).inserted }
            .sorted { lhs, rhs in
                let left = SearchLayout.score(lhs.element.title, needle)
                let right = SearchLayout.score(rhs.element.title, needle)
                if left != right { return left > right }
                let leftRole = SearchLayout.rolePriority(lhs.element.role)
                let rightRole = SearchLayout.rolePriority(rhs.element.role)
                if leftRole != rightRole { return leftRole > rightRole }
                return lhs.offset < rhs.offset
            }
            .prefix(limit)
            .map(\.element)
    }

    /// The most an artist expands to, so "play <artist>" on a large discography
    /// is a queue, not an afternoon of requests.
    static let maximumArtistTracks = 200

    /// What to put in the queue when this entry is asked for, in order.
    ///
    /// A song or an episode is itself. A book is itself too: the player plays a
    /// book whole. An album or playlist is its tracks. A show is its newest
    /// episode, which is what "play <podcast>" means in Apple Podcasts. An
    /// artist is their albums' tracks, capped.
    public static func queue(
        for entry: MediaEntry,
        server: any MediaServer
    ) async throws -> [MediaEntry] {
        switch entry.role {
        case .track, .episode, .book:
            return [entry]
        case .album:
            return try await server.fullBrowse(target: .album(id: entry.id.remoteID)).entries.filter(\.isPlayable)
        case .playlist:
            return try await server.fullBrowse(target: .playlist(id: entry.id.remoteID)).entries.filter(\.isPlayable)
        case .podcast:
            let episodes = try await server.browse(
                BrowseRequest(target: .podcast(id: entry.id.remoteID), offset: 0, limit: 20)
            ).entries.filter(\.isPlayable)
            let newest = episodes.max { ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast) }
            return newest.map { [$0] } ?? []
        case .artist:
            let albums = try await server.fullBrowse(target: .artist(id: entry.id.remoteID)).entries
                .filter { $0.role == .album }
            var tracks: [MediaEntry] = []
            for album in albums where tracks.count < maximumArtistTracks {
                tracks += try await server.fullBrowse(target: .album(id: album.id.remoteID)).entries.filter(\.isPlayable)
            }
            return Array(tracks.prefix(maximumArtistTracks))
        case .author, .series:
            return []
        }
    }

    /// The same answer from downloads alone, for when no server can be asked:
    /// an album or playlist is the tracks downloaded from it, in its own
    /// order; anything playable is itself if it is on the device.
    public static func offlineQueue(for entry: MediaEntry, downloads: [DownloadManifest]) -> [MediaEntry] {
        switch entry.role {
        case .album, .playlist:
            return downloads
                .filter { $0.groupID == entry.id.remoteID && $0.state.isPlayableOffline }
                .sorted { ($0.groupIndex ?? .max) < ($1.groupIndex ?? .max) }
                .map(\.asMediaEntry)
        case .track, .episode, .book:
            return downloads.contains { $0.id == entry.id && $0.state.isPlayableOffline } ? [entry] : []
        case .podcast, .artist, .author, .series:
            return []
        }
    }

    // MARK: - Identity

    /// An identifier that carries enough to rebuild the entry with no network:
    /// its role, its id and its title. Navidrome has no single-entry lookup, so
    /// a shortcut saved with only an id could not be turned back into anything
    /// to play after a relaunch.
    public static func identifier(for entry: MediaEntry) -> String {
        [entry.role.rawValue, entry.id.description, entry.title, entry.subtitle ?? ""]
            .joined(separator: separator)
    }

    public static func entry(fromIdentifier identifier: String) -> MediaEntry? {
        let fields = identifier.components(separatedBy: separator)
        guard fields.count == 4,
              let role = MediaEntry.Role(rawValue: fields[0]),
              let id = MediaID(fields[1])
        else { return nil }
        return MediaEntry(id: id, role: role, title: fields[2], subtitle: fields[3].isEmpty ? nil : fields[3])
    }

    /// A character no title or id contains.
    private static let separator = "\u{1F}"
}
