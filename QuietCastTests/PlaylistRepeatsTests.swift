import Foundation
import Testing
@testable import QuietCastCore

/// A playlist that holds one song twice (state-of-the-app §3.91).
///
/// `fullBrowse` dropped the second copy. A playlist's rows are addressed by
/// position, so every row after it sent the server an index one short: Remove
/// took out the wrong song, and Reorder, which sends the whole list back,
/// deleted the repeats.
private actor PlaylistServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let songs: [String]

    init(descriptor: ServerDescriptor, songs: [String]) {
        self.descriptor = descriptor
        self.songs = songs
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        let end = min(songs.count, request.offset + request.limit)
        guard request.offset < end else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: songs.count, hasMore: false)
        }
        let entries = songs[request.offset..<end].map { name in
            MediaEntry(
                id: MediaID(serverID: descriptor.id, kind: .music, remoteID: name),
                role: .track,
                title: name
            )
        }
        return BrowsePage(entries: entries, offset: request.offset, totalCount: songs.count, hasMore: end < songs.count)
    }

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

@Suite("A playlist with a song in it twice")
struct PlaylistRepeatsTests {
    private func server(_ songs: [String]) -> PlaylistServer {
        PlaylistServer(
            descriptor: ServerDescriptor(
                id: UUID(),
                kind: .navidrome,
                displayName: "Test",
                baseURL: URL(string: "https://music.example.test")!,
                username: "u"
            ),
            songs: songs
        )
    }

    @Test("Every row comes back, in the server's order, so a row's place is its index")
    func repeatsAreKept() async throws {
        let songs = ["a", "b", "a", "c", "b", "d"]
        let page = try await server(songs).fullBrowse(target: .playlist(id: "p"), pageSize: 4)
        #expect(page.entries.map(\.id.remoteID) == songs)
    }

    @Test("An album still drops an entry repeated across a page boundary")
    func albumsStillDropRepeats() async throws {
        let page = try await server(["a", "b", "a", "c"]).fullBrowse(target: .album(id: "x"), pageSize: 2)
        #expect(page.entries.map(\.id.remoteID) == ["a", "b", "c"])
    }
}
