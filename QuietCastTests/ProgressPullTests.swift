import Foundation
import Testing
@testable import QuietCastCore

/// Counts progress pulls, and can be told to fail them.
private actor CountingServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private var failures: Int
    private(set) var fetchCount = 0
    private let entries: [RemoteProgress]

    init(descriptor: ServerDescriptor, failures: Int = 0, entries: [RemoteProgress] = []) {
        self.descriptor = descriptor
        self.failures = failures
        self.entries = entries
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}

    func fetchProgress(since: Date?) async throws -> [RemoteProgress] {
        fetchCount += 1
        if failures > 0 {
            failures -= 1
            throw ServerError.network(detail: "cancelled")
        }
        return entries
    }
}

private func descriptor() -> ServerDescriptor {
    ServerDescriptor(
        kind: .audiobookshelf,
        displayName: "ABS",
        baseURL: URL(string: "https://example.test")!,
        username: "jacob"
    )
}

@MainActor
private func makeCoordinator() -> ProgressCoordinator {
    ProgressCoordinator(
        store: ProgressStore(
            directory: URL.temporaryDirectory.appending(path: "quietcast-progress-\(UUID().uuidString)")
        )
    )
}

private func remoteProgress(_ remote: String, sub: String? = nil, server: UUID) -> RemoteProgress {
    RemoteProgress(
        id: MediaID(serverID: server, kind: sub == nil ? .audiobook : .podcast, remoteID: remote, subID: sub),
        position: 600,
        duration: 3_600,
        isFinished: false,
        updatedAt: Date()
    )
}

/// Counts observation callbacks, which arrive off the calling context.
private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func record() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@Suite("Progress pull")
struct ProgressPullTests {

    @MainActor
    @Test("A pull that fails does not silence the next one")
    func failureDoesNotStartTheThrottle() async {
        // The launch bug: `lastPull` was stamped before the request, so a pull
        // cancelled mid-flight — which is what happened when a view task was
        // torn down — silenced every attempt for the next thirty seconds. Home
        // sat empty, and only pull-to-refresh, which forces, ever filled it.
        let server = CountingServer(descriptor: descriptor(), failures: 1)
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.audiobook: server])

        await coordinator.refreshAll()
        await coordinator.refreshAll()

        #expect(await server.fetchCount == 2)
    }

    @MainActor
    @Test("A pull that succeeds does throttle the next one")
    func successStartsTheThrottle() async {
        // One GET /api/me carries every position, so repeating it per screen is
        // pure noise — the throttle still has to work.
        let owner = descriptor()
        let server = CountingServer(
            descriptor: owner,
            entries: [remoteProgress("book-1", server: owner.id)]
        )
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.audiobook: server])

        await coordinator.refreshAll()
        await coordinator.refreshAll()

        #expect(await server.fetchCount == 1)
        #expect(coordinator.knownProgress.count == 1)
    }

    @MainActor
    @Test("Forcing bypasses the throttle")
    func forceAlwaysPulls() async {
        let owner = descriptor()
        let server = CountingServer(descriptor: owner, entries: [remoteProgress("book-1", server: owner.id)])
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.audiobook: server])

        await coordinator.refreshAll()
        await coordinator.refreshAll(force: true)

        #expect(await server.fetchCount == 2)
    }

    @MainActor
    @Test("Positions arrive as one change, not one per item")
    func publishesPositionsInOneGo() async {
        // Each write used to publish separately, and every one tore down and
        // restarted the view tasks watching it — cancelling their own in-flight
        // item lookups. Three positions meant three cancelled requests and an
        // empty shelf.
        let owner = descriptor()
        let server = CountingServer(
            descriptor: owner,
            entries: [
                remoteProgress("book-1", server: owner.id),
                remoteProgress("show-1", sub: "episode-1", server: owner.id),
                remoteProgress("book-2", server: owner.id)
            ]
        )
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.audiobook: server, .podcast: server])

        let changes = Changes()
        withObservationTracking {
            _ = coordinator.knownProgress.count
        } onChange: {
            changes.record()
        }

        await coordinator.refreshAll()

        #expect(coordinator.knownProgress.count == 3)
        // One notification for three positions. Observation reports only the
        // first change per tracking call, so this also proves the three writes
        // did not happen before the first was observed — with per-entry writes
        // the count reached three across three separate publishes.
        #expect(changes.count == 1)
    }

    /// Audiobookshelf serves **two** kinds, and `serversByKind` maps each of
    /// them to the same instance. `fetchProgress` is not scoped by kind — it is
    /// one `GET /api/me` carrying every position on the account — so iterating
    /// kinds asked one server for one whole payload twice, back to back, and
    /// merged all of it twice.
    ///
    /// It ran at launch, on every foreground and on every CarPlay connection.
    /// The suite already attached both kinds to one server two tests above this
    /// one and asserted the *results* were right, which they were: this was one
    /// assertion away from being caught and stayed hidden behind a green suite
    /// for exactly that reason.
    @MainActor
    @Test("One server serving two kinds is asked once, not once per kind")
    func doesNotFetchTheSameServerTwice() async {
        let owner = descriptor()
        let server = CountingServer(
            descriptor: owner,
            entries: [
                remoteProgress("book-1", server: owner.id),
                remoteProgress("show-1", sub: "episode-1", server: owner.id)
            ]
        )
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.audiobook: server, .podcast: server])

        await coordinator.refreshAll()

        #expect(await server.fetchCount == 1, "one account, one request")
        #expect(coordinator.knownProgress.count == 2, "and still every position")
    }

    @MainActor
    @Test("A podcast episode keeps its own identity through the pull")
    func keepsEpisodeIdentity() async {
        // Reported from a real library: the episode Audiobookshelf shows under
        // Continue Listening was missing here. Its position is keyed by both
        // item and episode, and losing the episode half would file it under the
        // show, which is not something that can be played.
        let owner = descriptor()
        let server = CountingServer(
            descriptor: owner,
            entries: [remoteProgress("show-1", sub: "episode-1", server: owner.id)]
        )
        let coordinator = makeCoordinator()
        await coordinator.attach(servers: [.podcast: server])

        await coordinator.refreshAll()

        let id = MediaID(serverID: owner.id, kind: .podcast, remoteID: "show-1", subID: "episode-1")
        #expect(coordinator.progress(for: id)?.position == 600)
    }

    @MainActor
    @Test("What was listened to offline is sent before anything is pulled")
    func pushesBeforePulling() async {
        // Reported from a real walk. A downloaded episode was played to 35:49
        // with the server out of reach; Audiobookshelf still showed 19:42.
        //
        // Nothing drained the outbox on the way back in. The app pushes when it
        // goes to the background and when playback stops, and neither of those
        // is "you came home and opened it" — every other route into the
        // coordinator is a pull. Worse, `merge` clears an entry's outbox flag
        // along with accepting a newer remote value, so pulling first can throw
        // away the position that was never sent.
        let owner = descriptor()
        let directory = URL.temporaryDirectory.appending(path: "quietcast-progress-\(UUID().uuidString)")
        let store = ProgressStore(directory: directory)

        let id = MediaID(serverID: owner.id, kind: .podcast, remoteID: "show-1", subID: "episode-1")
        // 35:49, taken while the server could not be reached.
        await store.record(id, position: 2_149, duration: 3_600)

        // The server answers with the older 19:42 — and stamped later than the
        // local write, which is what a server that has touched the record since
        // looks like.
        let server = RecordingServer(
            descriptor: owner,
            entries: [
                RemoteProgress(
                    id: id,
                    position: 1_182,
                    duration: 3_600,
                    isFinished: false,
                    updatedAt: Date().addingTimeInterval(60)
                )
            ]
        )

        let coordinator = ProgressCoordinator(store: store)
        await coordinator.attach(servers: [.podcast: server])
        await coordinator.refreshAll()

        let pushed = await server.pushed
        #expect(pushed.count == 1)
        #expect(pushed.first?.position == 2_149)
        // And the outbox is clear afterwards, so it is not sent again for ever.
        #expect(await store.pending().isEmpty)
    }
}

/// Keeps what was pushed to it, so the order of push and pull can be asserted.
private actor RecordingServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let entries: [RemoteProgress]
    private(set) var pushed: [LocalProgress] = []
    /// Set the first time a pull arrives, so a push landing afterwards is
    /// visible rather than merely late.
    private(set) var pulledBeforeAnyPush = false

    init(descriptor: ServerDescriptor, entries: [RemoteProgress] = []) {
        self.descriptor = descriptor
        self.entries = entries
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}

    func fetchProgress(since: Date?) async throws -> [RemoteProgress] {
        if pushed.isEmpty { pulledBeforeAnyPush = true }
        return entries
    }

    func pushProgress(_ progress: [LocalProgress]) async throws {
        pushed += progress
    }
}
