import Foundation
import Testing
@testable import QuietCastCore

/// A server that takes its time, and gives up when its request is cancelled,
/// as `URLSession` does.
private actor SlowServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let pushDelay: Duration
    private var failures: Int
    private(set) var pushed: [Double] = []
    private(set) var attempts = 0
    private(set) var cancelled = 0
    private var inFlight = 0
    private(set) var mostAtOnce = 0

    init(descriptor: ServerDescriptor, pushDelay: Duration = .zero, failingFirst failures: Int = 0) {
        self.descriptor = descriptor
        self.pushDelay = pushDelay
        self.failures = failures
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
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}

    func pushProgress(_ progress: [LocalProgress]) async throws {
        attempts += 1
        inFlight += 1
        mostAtOnce = max(mostAtOnce, inFlight)
        defer { inFlight -= 1 }
        do {
            try await Task.sleep(for: pushDelay)
        } catch {
            cancelled += 1
            throw error
        }
        if failures > 0 {
            failures -= 1
            throw ServerError.network(detail: "connection lost")
        }
        pushed += progress.map(\.position)
    }
}

/// §3.113: read off the developer's phone after a day in a car, 2026-12-27.
@MainActor
@Suite("A place that is slow to send")
struct SlowPushTests {
    private let descriptor = ServerDescriptor(
        kind: .audiobookshelf,
        displayName: "ABS",
        baseURL: URL(string: "https://example.test")!,
        username: "jacob"
    )

    private func eventually(within seconds: Double = 2, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private var book: MediaID { MediaID(serverID: descriptor.id, kind: .audiobook, remoteID: "book-1") }

    private func coordinator(with server: SlowServer) async -> (ProgressCoordinator, ProgressStore) {
        let store = ProgressStore(
            directory: URL.temporaryDirectory
                .appending(path: "quietcast-slow-\(UUID().uuidString)", directoryHint: .isDirectory)
        )
        let coordinator = ProgressCoordinator(store: store)
        await coordinator.attach(servers: [.audiobook: server])
        return (coordinator, store)
    }

    /// 82 saves in one day were cancelled by the app itself, five seconds
    /// after each began: the next position replaced the flush timer, and the
    /// timer's task was the one sending. On a weak signal five seconds is not
    /// one handshake, so for eleven minutes at a time nothing arrived.
    @Test("A save that is on its way is not cancelled by the next position")
    func theNextPositionDoesNotCancelASend() async throws {
        let server = SlowServer(descriptor: descriptor, pushDelay: .milliseconds(300))
        let (coordinator, _) = await coordinator(with: server)

        coordinator.record(book, position: 100, duration: 3_600)
        // The timer's own flush, with no wait in front of it.
        coordinator.endPlayback()
        try #require(await eventually { await server.attempts == 1 }, "setup: the send did not start")

        // Ten seconds on, in the car: the next position, while that is in flight.
        coordinator.record(book, position: 110, duration: 3_600)

        let arrived = await eventually(within: 2) { await server.pushed == [100] }
        let pushed = await server.pushed
        let cancelled = await server.cancelled
        #expect(arrived, "the server was sent \(pushed), with \(cancelled) request(s) cancelled")
        #expect(cancelled == 0)
    }

    /// A server keeps whichever place arrives last, so two sends in flight at
    /// once can leave it holding the older one.
    @Test("Saves go one at a time, in the order they were asked for")
    func sendsDoNotOverlap() async throws {
        let server = SlowServer(descriptor: descriptor, pushDelay: .milliseconds(200))
        let (coordinator, store) = await coordinator(with: server)

        coordinator.record(book, position: 100, duration: 3_600)
        let first = Task { await coordinator.flush() }
        try #require(await eventually { await server.attempts == 1 }, "setup: the first send did not start")
        coordinator.record(book, position: 110, duration: 3_600)
        let second = await coordinator.flush()
        _ = await first.value

        #expect(second)
        #expect(await server.mostAtOnce == 1, "two sends were in flight at once")
        #expect(await server.pushed == [100, 110])
        #expect(await store.pending().isEmpty)
    }

    /// The last place of a drive was refused as the car disconnected and the
    /// network changed. The retry was a timer, the app was suspended, and two
    /// hours later the server was 2 minutes 36 seconds behind the phone.
    @Test("A save refused as the app is about to be suspended is tried once more")
    func aRefusedSaveIsTriedAgain() async throws {
        let server = SlowServer(descriptor: descriptor, failingFirst: 1)
        let (coordinator, store) = await coordinator(with: server)

        coordinator.record(book, position: 100, duration: 3_600)
        await coordinator.flushBeforeSuspension(secondTryAfter: .milliseconds(20))

        #expect(await server.attempts == 2)
        #expect(await server.pushed == [100])
        #expect(await store.pending().isEmpty)
    }

    @Test("And one that arrives is not sent twice")
    func aSaveThatArrivesIsSentOnce() async throws {
        let server = SlowServer(descriptor: descriptor)
        let (coordinator, _) = await coordinator(with: server)

        coordinator.record(book, position: 100, duration: 3_600)
        await coordinator.flushBeforeSuspension(secondTryAfter: .milliseconds(20))
        try await Task.sleep(for: .milliseconds(80))

        #expect(await server.attempts == 1)
    }

    @Test("A flush says whether what was owed was sent")
    func flushReportsWhatHappened() async throws {
        let server = SlowServer(descriptor: descriptor, failingFirst: 1)
        let (coordinator, _) = await coordinator(with: server)

        #expect(await coordinator.flush(), "nothing owed is nothing unsent")
        coordinator.record(book, position: 100, duration: 3_600)
        #expect(await coordinator.flush() == false)
        #expect(await coordinator.flush())
    }
}
