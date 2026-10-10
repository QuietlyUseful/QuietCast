import Foundation
import Testing
@testable import QuietCastCore

/// A server whose authentication takes a controllable amount of time, and which
/// records when it started and finished.
private actor SlowServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let delay: Duration
    private(set) var startedAt: ContinuousClock.Instant?
    private(set) var finishedAt: ContinuousClock.Instant?

    init(descriptor: ServerDescriptor, delay: Duration) {
        self.descriptor = descriptor
        self.delay = delay
    }

    var capabilities: ServerCapabilities {
        get async { descriptor.kind == .navidrome ? .navidrome() : .audiobookshelf() }
    }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }

    func authenticate() async throws {
        startedAt = ContinuousClock.now
        try? await Task.sleep(for: delay)
        finishedAt = ContinuousClock.now
    }

    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        SearchResults(entries: [])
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

/// What a car waits for.
///
/// The complaint these exist for: **CarPlay took thirty to sixty seconds to
/// show anything**, on a real drive. None of it was one slow call — it was
/// several, one behind the other, all before the first template was drawn.
@Suite("Startup latency")
struct StartupLatencyTests {

    /// Two servers used to authenticate one after the other, so a slow or
    /// unreachable one added its whole timeout to the other's. Everything
    /// downstream — `bootstrap()`, and with it the car's first screen — waited
    /// on the total.
    @Test("Servers authenticate at the same time, not one after the other")
    @MainActor
    func serversConnectConcurrently() async throws {
        let delay = Duration.milliseconds(300)
        let music = ServerDescriptor(
            kind: .navidrome,
            displayName: "Navidrome",
            baseURL: URL(string: "https://music.test")!,
            username: "jacob"
        )
        let books = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Audiobookshelf",
            baseURL: URL(string: "https://books.test")!,
            username: "jacob"
        )

        let slowMusic = SlowServer(descriptor: music, delay: delay)
        let slowBooks = SlowServer(descriptor: books, delay: delay)

        // Saved by one store, then reopened by another — the cold-launch shape,
        // which is what leaves both connections `.idle` for `connectAll` to pick
        // up.
        let credentials = InMemoryCredentialStore()
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let seeding = ServerStore(credentials: credentials, defaults: defaults)
        // Seeded with instant stand-ins: `commit` only persists the descriptor
        // and its credential, and paying the delay here would just make the test
        // slower without measuring anything.
        for descriptor in [music, books] {
            let instant = SlowServer(descriptor: descriptor, delay: .zero)
            try await instant.authenticate()
            try await seeding.commit(.init(descriptor: descriptor, libraries: [], server: instant))
        }

        let store = ServerStore(credentials: credentials, defaults: defaults)
        #expect(store.connections.count == 2)
        store.serverFactory = { descriptor, _, _ in
            descriptor.kind == .navidrome ? slowMusic : slowBooks
        }

        let started = ContinuousClock.now
        await store.connectAll()
        let elapsed = ContinuousClock.now - started

        // Sequential would be at least two delays. Concurrent is a shade over
        // one. The midpoint separates them without being sensitive to how busy
        // the machine is.
        #expect(
            elapsed < delay * 1.8,
            "two servers took \(elapsed) for a \(delay) authentication each — that is sequential"
        )

        // The direct statement of the property, immune to timing noise: the
        // second server started before the first had finished.
        let musicStart = await slowMusic.startedAt
        let musicEnd = await slowMusic.finishedAt
        let booksStart = await slowBooks.startedAt
        #expect(musicStart != nil && booksStart != nil, "both must have been attempted")
        if let musicEnd, let booksStart {
            #expect(booksStart < musicEnd, "the second waited for the first to finish")
        }
    }
}

// MARK: - Local positions

@Suite("Positions available without a server")
struct LocalProgressTests {

    /// The car's *Resume* screen reads `knownProgress`, and the only thing that
    /// ever filled it was the end of a **server pull**. So the one screen a
    /// drive starts with could not be drawn until two authentications and a
    /// `GET /api/me` had completed — even though every position it needed had
    /// been on disk since the moment it was recorded.
    @Test("Recorded positions are readable with no network at all")
    func loadsFromDiskWithoutAServer() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "hobbit")

        let store = ProgressStore(directory: directory)
        await store.record(id, position: 3_600, duration: 40_000, isFinished: false)

        // A fresh coordinator over the same directory — the cold-launch case.
        let coordinator = await ProgressCoordinator(store: ProgressStore(directory: directory))
        #expect(await coordinator.knownProgress.isEmpty, "nothing until it is asked for")

        await coordinator.loadLocalPositions()

        let recovered = await coordinator.progress(for: id)
        #expect(recovered?.position == 3_600, "the position was on disk the whole time")
    }

    /// Called on every CarPlay connection, so it will run while something is
    /// already playing. Filling only the gaps is what stops it rewinding a
    /// position taken since — the single most damaging bug this app can have.
    @Test("Loading from disk does not overwrite a fresher value already in hand")
    func doesNotClobberNewerValues() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "hobbit")

        let store = ProgressStore(directory: directory)
        await store.record(id, position: 10, duration: 40_000, isFinished: false)

        let coordinator = await ProgressCoordinator(store: ProgressStore(directory: directory))
        await coordinator.loadLocalPositions()
        #expect(await coordinator.progress(for: id)?.position == 10)

        // Now listening, well past what was on disk. `record` does its write in
        // a detached task, so the test waits for it rather than assuming — the
        // first version of this raced and read the stale value.
        await coordinator.record(id, position: 9_000, duration: 40_000)
        var waited = 0
        while await coordinator.progress(for: id)?.position != 9_000, waited < 200 {
            try await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        #expect(await coordinator.progress(for: id)?.position == 9_000, "the write never landed")

        // A second connection, mid-listen.
        await coordinator.loadLocalPositions()

        #expect(
            await coordinator.progress(for: id)?.position == 9_000,
            "reading the disk must not rewind a position taken since"
        )
    }
}
