import Foundation
import Testing
@testable import QuietCastCore

/// Finding something to play by name, and what playing it means (Phase 4,
/// "play <X> in QuietCast").
struct MediaLookupTests {

    private let server = UUID()

    private func entry(_ title: String, _ role: MediaEntry.Role, kind: MediaKind = .music, id: String? = nil, published: Date? = nil) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: id ?? title),
            role: role,
            title: title,
            publishedAt: published
        )
    }

    /// Answers `browse` by target, so an expansion can be followed.
    private actor BrowsingServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome, displayName: "Test", baseURL: URL(string: "https://example.invalid")!, username: "demo"
        )
        let pages: [BrowseRequest.Target: [MediaEntry]]
        init(pages: [BrowseRequest.Target: [MediaEntry]]) { self.pages = pages }

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            let entries = pages[request.target] ?? []
            return BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false)
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notFound(id) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notFound(id) }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    @Test("The best-named match comes first; authors and series are not offered")
    func ranksByName() {
        let ranked = MediaLookup.rank(
            [
                entry("Songs from Frozen", .track),
                entry("Terry Pratchett", .author, kind: .audiobook),
                entry("Frozen", .track, id: "tr-frozen"),
                entry("Frozen", .album, id: "al-frozen")
            ],
            query: "frozen",
            limit: 10
        )
        #expect(ranked.map(\.role) == [.album, .track, .track], "the album before its song on the same name")
        #expect(ranked.first?.title == "Frozen")
    }

    @Test("An identifier rebuilds the entry with no network")
    func identifierRoundTrips() throws {
        let original = MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show-1", subID: "ep-9"),
            role: .episode,
            title: "Low Tide | Part 2",
            subtitle: "Field Notes"
        )
        let rebuilt = try #require(MediaLookup.entry(fromIdentifier: MediaLookup.identifier(for: original)))
        #expect(rebuilt.id == original.id)
        #expect(rebuilt.role == .episode)
        #expect(rebuilt.title == original.title)
        #expect(rebuilt.subtitle == "Field Notes")
    }

    @Test("An album plays its tracks; a show plays its newest episode")
    func expandsCollections() async throws {
        let album = entry("Halflight", .album, id: "al-1")
        let show = entry("Field Notes", .podcast, kind: .podcast, id: "show-1")
        let older = entry("Episode 1", .episode, kind: .podcast, id: "ep-1", published: Date(timeIntervalSince1970: 1_000))
        let newer = entry("Episode 2", .episode, kind: .podcast, id: "ep-2", published: Date(timeIntervalSince1970: 2_000))
        let fake = BrowsingServer(pages: [
            .album(id: "al-1"): [entry("One", .track), entry("Two", .track)],
            .podcast(id: "show-1"): [older, newer]
        ])

        #expect(try await MediaLookup.queue(for: album, server: fake).map(\.title) == ["One", "Two"])
        #expect(try await MediaLookup.queue(for: show, server: fake).map(\.title) == ["Episode 2"])
    }

    @Test("With no server, an album plays what was downloaded of it, in album order")
    func offlineAlbumInOrder() {
        let album = entry("Halflight", .album, id: "al-1")
        func track(_ index: Int) -> DownloadManifest {
            var manifest = DownloadManifest(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(index)"),
                title: "Track \(index)",
                parts: [DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3", state: .completed)]
            )
            manifest.groupID = "al-1"
            manifest.groupIndex = index
            return manifest
        }
        let queue = MediaLookup.offlineQueue(for: album, downloads: [track(2), track(0), track(1)])
        #expect(queue.map(\.title) == ["Track 0", "Track 1", "Track 2"])
    }
}
