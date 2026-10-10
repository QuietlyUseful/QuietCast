import Foundation
import Testing
@testable import QuietCastCore

/// Browsing into a container, from every store that offers it.
///
/// `MusicLibraryStore` grew a paging `fullBrowse` after a single `limit: 500`
/// was found silently returning a prefix — "download this show" fetched the
/// first 500 episodes and reported success, with nothing anywhere saying so.
/// **The fix went into that one store.** `HomeStore.children(of:)` and
/// `SearchStore.children(of:)` were written afterwards as deliberately thinner
/// copies, and both were the unfixed shape: one request, `limit: 500`,
/// `hasMore` discarded.
///
/// That is not a dormant path. `HomeView.toggleDownload` and
/// `SearchView.toggleDownload` both route through them, and a long-press
/// "Download" on a podcast show from Home is the very gesture the original
/// fault was reported against — so the bug was fixed in the store least likely
/// to be the one used for it.
///
/// All three now call `MediaServer.fullBrowse`.
private actor DeepShowServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor

    /// How many episodes the "server" holds — comfortably past the old cap.
    private let total: Int
    private(set) var requests: [(offset: Int, limit: Int)] = []

    init(descriptor: ServerDescriptor, total: Int) {
        self.descriptor = descriptor
        self.total = total
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        requests.append((request.offset, request.limit))
        let end = min(total, request.offset + request.limit)
        guard request.offset < end else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: total, hasMore: false)
        }
        let entries = (request.offset..<end).map { index in
            MediaEntry(
                id: MediaID(
                    serverID: descriptor.id,
                    kind: .podcast,
                    remoteID: "show-1",
                    subID: "ep-\(index)"
                ),
                role: .episode,
                title: "Episode \(index)"
            )
        }
        return BrowsePage(
            entries: entries,
            offset: request.offset,
            totalCount: total,
            hasMore: end < total
        )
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

@Suite("Browsing into a container")
@MainActor
struct ContainerPagingTests {

    /// Past the old `limit: 500`, so a single unpaged request is visibly short.
    private static let episodeCount = 640

    /// One id across every stub, so three stores browsing "the same server"
    /// really are comparable — a `MediaID` embeds the server's own `UUID`.
    private static let serverID = UUID()

    private func makeServer() -> DeepShowServer {
        DeepShowServer(
            descriptor: ServerDescriptor(
                id: Self.serverID,
                kind: .audiobookshelf,
                displayName: "Test",
                baseURL: URL(string: "https://example.invalid")!,
                username: "demo"
            ),
            total: Self.episodeCount
        )
    }

    private var show: MediaEntry {
        MediaEntry(
            id: MediaID(serverID: UUID(), kind: .podcast, remoteID: "show-1"),
            role: .podcast,
            title: "A very long-running show"
        )
    }

    @Test("Home's long-press reaches every episode, not the first 500")
    func homeStorePagesThroughAShow() async throws {
        let server = makeServer()
        let store = HomeStore()
        store.attach(servers: [.podcast: server])

        let children = try await store.children(of: show)

        #expect(children.count == Self.episodeCount)
        #expect(await server.requests.count > 1, "one request cannot have covered 640 episodes")
    }

    @Test("Search's long-press does too")
    func searchStorePagesThroughAShow() async throws {
        let server = makeServer()
        let store = SearchStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.attach(servers: [.podcast: server])

        let children = try await store.children(of: show)

        #expect(children.count == Self.episodeCount)
        #expect(await server.requests.count > 1)
    }

    /// The three copies now share one implementation, so they cannot answer
    /// differently — which is the actual fix, and the thing that would regress
    /// if someone reintroduced a "thinner" local version.
    @Test("Every store gives the same answer")
    func everyStoreAgrees() async throws {
        let home = HomeStore()
        let homeServer = makeServer()
        home.attach(servers: [.podcast: homeServer])

        let search = SearchStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let searchServer = makeServer()
        search.attach(servers: [.podcast: searchServer])

        let library = MusicLibraryStore(
            cache: LibraryCache(
                directory: URL.temporaryDirectory.appending(path: "qc-paging-\(UUID().uuidString)")
            ),
            defaults: UserDefaults(suiteName: UUID().uuidString)!
        )
        let libraryServer = makeServer()
        library.attach(servers: [.podcast: libraryServer])

        let fromHome = try await home.children(of: show)
        let fromSearch = try await search.children(of: show)
        let fromLibrary = try await library.children(of: show)

        #expect(fromHome.count == fromSearch.count)
        #expect(fromSearch.count == fromLibrary.count)
        #expect(fromHome.map(\.id) == fromLibrary.map(\.id))
    }
}
