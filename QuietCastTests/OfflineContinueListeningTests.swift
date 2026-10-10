import Foundation
import Testing
@testable import QuietCastCore

/// A server that answers everything, and counts how often it was asked for an
/// entry — which is the whole question here.
///
/// It also **takes its time**, because a server that fails fast is not the case
/// this is about. `waitsForConnectivity` means a weak connection holds a
/// request rather than refusing it, so the fault being tested is a shelf that
/// waits, not a shelf that errors — the same distinction
/// `PlaybackControllerTests` draws for the same reason.
private actor SlowStubServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let delay: Duration
    private(set) var entryAsks = 0

    init(descriptor: ServerDescriptor, delay: Duration = .zero) {
        self.descriptor = descriptor
        self.delay = delay
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }

    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }

    func entry(for id: MediaID) async throws -> MediaEntry {
        entryAsks += 1
        if delay != .zero { try? await Task.sleep(for: delay) }
        return MediaEntry(
            id: id,
            role: .book,
            title: "From the server",
            artwork: .url(URL(string: "https://audio.example.test/cover?token=abc")!)
        )
    }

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

/// "Continue listening" is the one shelf on Home that does not need a server,
/// and it was the one shelf that behaved as though it did.
///
/// Every row was resolved with `server.entry(for:)`, and both routes into the
/// rebuild were behind `guard isConnected`. So a phone with no signal showed no
/// resume shelf at all — over a downloaded book the listener was eight hours
/// into — and Home fell back to a flat list of everything downloaded, which
/// answers "what do I have" rather than "what was I in the middle of".
@Suite("Continue listening offline")
@MainActor
struct OfflineContinueListeningTests {

    private let serverID = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000004")!

    private func bookID() -> MediaID {
        MediaID(serverID: serverID, kind: .audiobook, remoteID: "bk-1")
    }

    private func descriptor() -> ServerDescriptor {
        ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Test",
            baseURL: URL(string: "https://audio.example.test")!,
            username: "jacob"
        )
    }

    /// A download of the book, with its cover already on this device.
    private func downloadedEntry() -> MediaEntry {
        MediaEntry(
            id: bookID(),
            role: .book,
            title: "Harry Potter and the Philosopher's Stone",
            subtitle: "J.K. Rowling",
            artwork: .local(URL(filePath: "/downloads/bk-1/.quietcast-cover"))
        )
    }

    private func partWayThrough() -> [MediaID: LocalProgress] {
        [
            bookID(): LocalProgress(
                id: bookID(),
                position: 29_448,
                duration: 30_304,
                isFinished: false,
                updatedAt: Date()
            )
        ]
    }

    /// The report: no signal, a downloaded book eight hours in, and an empty
    /// shelf.
    @Test("With no server at all, the shelf is built from what is downloaded")
    func buildsFromDownloadsWithNoServer() async {
        let store = HomeStore()
        let downloaded = downloadedEntry()
        store.offlineEntry = { $0 == downloaded.id ? downloaded : nil }

        // Deliberately no `attach`: this is a phone with nothing connected.
        #expect(!store.isConnected)
        await store.load(progress: partWayThrough())

        #expect(store.continueListening.count == 1, "a downloaded book part-way through is still something to continue")
        #expect(store.continueListening.first?.id == downloaded.id)
        #expect(
            store.continueListening.first?.artwork == downloaded.artwork,
            "and it draws the cover downloaded with it, not a URL to a server that is not there"
        )
    }

    /// The other route in — the one that runs every ten seconds while something
    /// is playing. It carried the same gate.
    @Test("The resume-shelf refresh also answers with no server")
    func refreshAnswersWithNoServer() async {
        let store = HomeStore()
        let downloaded = downloadedEntry()
        store.offlineEntry = { $0 == downloaded.id ? downloaded : nil }

        await store.refreshContinueListening(progress: partWayThrough())

        #expect(store.continueListening.count == 1)
    }

    /// **Downloaded beats the server, and beats it before the request is made.**
    /// A weak signal does not make `entry(for:)` fail, it makes it slow — so
    /// asking first and preferring the answer is a two-minute shelf for a row
    /// describing something already on the phone.
    @Test("A downloaded item is not looked up on the server at all")
    func downloadedItemsSkipTheServerEntirely() async throws {
        let store = HomeStore()
        let downloaded = downloadedEntry()
        store.offlineEntry = { $0 == downloaded.id ? downloaded : nil }

        let server = SlowStubServer(descriptor: descriptor(), delay: .seconds(2))
        store.attach(servers: [.audiobook: server, .podcast: server])

        let began = ContinuousClock.now
        await store.load(progress: partWayThrough())
        let elapsed = ContinuousClock.now - began

        #expect(elapsed < .seconds(1), "the shelf must not wait on a server for a row it can read off disk")
        #expect(await server.entryAsks == 0)
        #expect(store.continueListening.first?.title == downloaded.title)
    }

    /// The fallback is a fallback, not a replacement: anything *not* downloaded
    /// still comes from the server, exactly as before.
    @Test("An item that is not downloaded still comes from the server")
    func undownloadedItemsStillResolveRemotely() async {
        let store = HomeStore()
        store.offlineEntry = { _ in nil }

        let server = SlowStubServer(descriptor: descriptor())
        store.attach(servers: [.audiobook: server, .podcast: server])

        await store.load(progress: partWayThrough())

        #expect(store.continueListening.first?.title == "From the server")
        #expect(await server.entryAsks == 1)
    }
}
