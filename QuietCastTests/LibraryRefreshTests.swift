import Foundation
import Testing
@testable import QuietCastCore

/// A change made on the server reaches every screen when the listener asks.
///
/// Reported 2026-09-26: a book tidied up in Audiobookshelf stayed as it was in
/// the app. Pull-to-refresh reloaded only the one list on screen, and every
/// other list and Home's shelves went on answering from `LibraryCache` for up
/// to an hour.
@MainActor
@Suite("Refreshing from the servers")
struct LibraryRefreshTests {

    private func scratchCache() -> LibraryCache {
        LibraryCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("library-refresh-\(UUID().uuidString)"))
    }

    private func page() -> BrowsePage {
        BrowsePage(
            entries: [MediaEntry(id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"), role: .book, title: "Gone")],
            offset: 0,
            totalCount: 1,
            hasMore: false
        )
    }

    @Test("Every cached page is dropped, not only the one on screen, and screens are told to reload")
    func dropsEveryPage() async {
        let cache = scratchCache()
        let serverID = UUID()
        let books = LibraryCache.key(serverID: serverID, target: .libraryRoot(libraryID: "lib-1"))
        let recent = LibraryCache.key(serverID: serverID, target: .recentlyAdded(kind: .audiobook)) + "-home"
        await cache.store(page(), forKey: books)
        await cache.store(page(), forKey: recent)

        let servers = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        )
        let before = servers.contentGeneration
        await servers.refreshContent(cache: cache)

        #expect(await cache.page(forKey: books) == nil)
        #expect(await cache.page(forKey: recent) == nil, "Home's shelf must not keep the old book either")
        #expect(servers.contentGeneration == before + 1)
    }
}

@Suite("A track's album")
struct TrackAlbumTests {

    private let track = MediaID(serverID: UUID(), kind: .music, remoteID: "t-1")

    @Test("The mini player shows the album under a track, not the list of artists")
    func musicShowsAlbum() {
        var item = PlaybackItem(
            id: track,
            title: "Waving Through a Window",
            subtitle: "Ben Platt, Kristolyn Lloyd, Will Roland",
            timeline: .single(duration: 240, source: .remote(URL(string: "https://x.invalid/a")!))
        )
        item.album = "Dear Evan Hansen"
        #expect(MiniPlayerText.detail(for: item, chapterTitle: nil) == "Dear Evan Hansen")

        item.album = nil
        #expect(MiniPlayerText.detail(for: item, chapterTitle: nil) == "Ben Platt, Kristolyn Lloyd, Will Roland",
                "a download from before albums were captured still says something")
    }

    @Test("A book still shows its chapter, then its author")
    func spokenShowsChapter() {
        let item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"),
            title: "The Infinite Extent",
            subtitle: "Dennis E. Taylor",
            timeline: .single(duration: 900, source: .remote(URL(string: "https://x.invalid/b")!))
        )
        #expect(MiniPlayerText.detail(for: item, chapterTitle: "Chapter 3") == "Chapter 3")
        #expect(MiniPlayerText.detail(for: item, chapterTitle: nil) == "Dennis E. Taylor")
    }

    @Test("A browsed track carries its album into what plays")
    func navidromeCarriesAlbum() async throws {
        let server = NavidromeServer(
            descriptor: ServerDescriptor(
                kind: .navidrome,
                displayName: "Music",
                baseURL: URL(string: "https://music.example.invalid")!,
                username: "demo"
            ),
            credential: .password("demo")
        )
        var entry = MediaEntry(id: MediaID(serverID: server.id, kind: .music, remoteID: "t-1"), role: .track, title: "Song", subtitle: "Many, Artists", duration: 200)
        entry.album = "The Album"
        let item = try await server.playbackItem(for: entry)
        #expect(item.album == "The Album")
    }

    @Test("A download keeps the album, and one written before it existed still opens")
    func manifestKeepsAlbum() throws {
        var item = PlaybackItem(
            id: track,
            title: "Song",
            subtitle: "Artist",
            timeline: .single(duration: 200, source: .remote(URL(string: "https://x.invalid/a")!))
        )
        item.album = "The Album"
        let manifest = DownloadManifest.make(for: item)
        let data = try JSONEncoder().encode(manifest)
        #expect(try JSONDecoder().decode(DownloadManifest.self, from: data).album == "The Album")

        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "album")
        let legacy = try JSONDecoder().decode(DownloadManifest.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.album == nil)
        #expect(legacy.title == "Song")
    }
}
