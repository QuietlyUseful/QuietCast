import Foundation
import Testing
@testable import QuietCastCore

/// Paging when the adapter returns fewer rows than it read.
///
/// Introduced alongside the Audiobookshelf e-book filter
/// (`AudiobookshelfLibrarySelectionTests`): once an adapter can drop an item,
/// `entries.count` stops being how far into the server's list a page reached,
/// and every offset counted in it is wrong. The failure is not subtle — a page
/// filtered away entirely leaves the offset where it was, so the request
/// repeats for ever and the rest of the library is unreachable — but nothing in
/// the suite could see it, because until now no adapter filtered.
///
/// See `BrowsePage.consumedCount`.
private actor FilteringServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor

    /// How many items the "server" holds.
    private let total: Int
    /// Indices the adapter drops — the e-books.
    private let dropped: Set<Int>
    /// Every offset asked for, in order. The assertion this suite exists for.
    private(set) var requestedOffsets: [Int] = []

    init(descriptor: ServerDescriptor, total: Int, dropped: Set<Int>) {
        self.descriptor = descriptor
        self.total = total
        self.dropped = dropped
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        requestedOffsets.append(request.offset)
        let end = min(total, request.offset + request.limit)
        guard request.offset < end else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: total, hasMore: false)
        }
        let window = Array(request.offset..<end)
        let entries = window
            .filter { !dropped.contains($0) }
            .map { index in
                MediaEntry(
                    id: MediaID(
                        serverID: descriptor.id,
                        kind: .audiobook,
                        remoteID: "item-\(index)"
                    ),
                    role: .book,
                    title: "Item \(index)"
                )
            }
        return BrowsePage(
            entries: entries,
            offset: request.offset,
            totalCount: total,
            hasMore: end < total,
            // The whole point: read `window.count`, returned `entries.count`.
            consumedCount: window.count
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

@MainActor
private func makeStore(pageSize: Int) -> MusicLibraryStore {
    let name = "quietcast.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return MusicLibraryStore(
        pageSize: pageSize,
        cache: LibraryCache(
            directory: URL.temporaryDirectory.appending(path: "quietcast-tests-\(UUID().uuidString)")
        ),
        defaults: defaults
    )
}

private let descriptor = ServerDescriptor(
    kind: .audiobookshelf,
    displayName: "Audiobookshelf",
    baseURL: URL(string: "https://books.example.test")!,
    username: "demo"
)

@Suite("Filtered browse paging")
@MainActor
struct FilteredBrowsePagingTests {

    /// **The decisive one.** Ten e-books at the front of a book library — which
    /// is exactly what a library sorted by title does when the e-books happen
    /// to sort first — filter the whole first page away.
    ///
    /// Against the unfixed store, which asked for `offset: entries.count`, the
    /// second request repeats `offset: 0`, gets the same ten e-books, filters
    /// them all again, and never reaches item 10. The library is permanently
    /// empty over ninety audiobooks.
    @Test("A page filtered away entirely still advances to the next one")
    func fullyFilteredPageStillAdvances() async {
        let server = FilteringServer(
            descriptor: descriptor,
            total: 100,
            dropped: Set(0..<10)
        )
        let store = makeStore(pageSize: 10)
        store.attach(servers: [.audiobook: server])
        store.select(LibraryFilter.books)
        await store.load(force: true)

        #expect(store.entries.isEmpty, "the first page really is all e-books")
        #expect(store.hasMore, "the server said there is more, and there is")

        await store.loadMore()

        let offsets = await server.requestedOffsets
        #expect(offsets == [0, 10], "the second request must not repeat offset 0")
        #expect(store.entries.count == 10)
        #expect(store.entries.first?.title == "Item 10")
    }

    /// The partial case, over enough pages that a drifting offset compounds.
    /// Every third item is an e-book, so each page of twelve returns eight.
    @Test("Offsets stay in the server's terms across several partial pages")
    func partiallyFilteredPagesKeepTheirPlace() async {
        let dropped = Set(stride(from: 0, to: 60, by: 3))
        let server = FilteringServer(descriptor: descriptor, total: 60, dropped: dropped)
        let store = makeStore(pageSize: 12)
        store.attach(servers: [.audiobook: server])
        store.select(LibraryFilter.books)
        await store.load(force: true)

        while store.hasMore {
            let before = store.entries.count
            await store.loadMore()
            // A page that adds nothing would spin; the assertion below would
            // never be reached, so fail here rather than hang the suite.
            guard store.entries.count > before else { break }
        }

        let offsets = await server.requestedOffsets
        #expect(offsets == [0, 12, 24, 36, 48], "one request per page, no window read twice")
        // 60 items, every third dropped, is 40 books — and every one of them
        // must arrive exactly once.
        #expect(store.entries.count == 40)
        #expect(Set(store.entries.map(\.id)).count == 40, "no duplicates from re-read windows")
    }

    /// An adapter that filters nothing must page exactly as it always did.
    /// `consumedCount` defaults to `entries.count`, and this is what proves the
    /// default is the old behaviour rather than a new one.
    @Test("An unfiltered adapter pages exactly as before")
    func unfilteredPagingIsUnchanged() async {
        let server = FilteringServer(descriptor: descriptor, total: 25, dropped: [])
        let store = makeStore(pageSize: 10)
        store.attach(servers: [.audiobook: server])
        store.select(LibraryFilter.books)
        await store.load(force: true)

        while store.hasMore {
            let before = store.entries.count
            await store.loadMore()
            guard store.entries.count > before else { break }
        }

        let offsets = await server.requestedOffsets
        #expect(offsets == [0, 10, 20])
        #expect(store.entries.count == 25)
    }
}
