import Foundation
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// Work the app does with no window on screen.
///
/// **The fault this pins.** Servers reach the download manager and the progress
/// coordinator only through `AppServices.serversDidChange()`, and the only
/// callers of that were the phone window's `.task(id:)` and the CarPlay scene.
/// Everything that runs without a window called `bootstrap()` alone: the
/// background podcast refresh, a Siri intent, and a relaunch for a background
/// download. `bootstrap()` connects the servers and attaches them to nothing.
/// So a background refresh with auto-download switched on found the new
/// episode, handed it to `DownloadManager.download`, and that returned at its
/// first line, `guard let server = serversByKind[item.id.kind] else { continue }`.
/// The notification went out; the episode never downloaded.
@Suite("Work with no window")
@MainActor
struct BackgroundWorkTests {

    private actor BooksServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("token") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Episode", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        // Refused, so nothing reaches the network. Whether a manifest was
        // written at all is the question here, not what the transfer did.
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            throw ServerError.notAuthenticated
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    /// An `AppServices` as a cold launch with no window would find it: one
    /// Audiobookshelf server saved on a previous run, nothing connected yet.
    private func coldServices(pro: ProStore? = nil) async throws -> (AppServices, ServerDescriptor, URL) {
        let directory = URL.temporaryDirectory.appending(path: "qc-headless-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")

        let descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!,
            username: "jacob"
        )
        let seeding = ServerStore(credentials: credentials, defaults: defaults)
        try await seeding.commit(.init(descriptor: descriptor, libraries: [], server: BooksServer(descriptor: descriptor)))

        let servers = ServerStore(credentials: credentials, defaults: defaults)
        servers.serverFactory = { descriptor, _, _ in BooksServer(descriptor: descriptor) }

        let services = AppServices(
            servers: servers,
            player: PlaybackController(),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.headless.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: pro ?? .ownedForTesting()
        )
        return (services, descriptor, directory)
    }

    @Test("A download asked for with no window is actually queued")
    func backgroundWorkCanDownload() async throws {
        let (services, descriptor, directory) = try await coldServices()
        defer { try? FileManager.default.removeItem(at: directory) }

        await services.prepareForBackgroundWork()

        // What `PodcastAutoDownloader.sweep` does with a new episode.
        let id = MediaID(serverID: descriptor.id, kind: .podcast, remoteID: "show-1", subID: "ep-9")
        let episode = PlaybackItem(
            id: id,
            title: "A new episode",
            timeline: .single(duration: 60, source: .remote(descriptor.baseURL))
        )
        await services.downloads.download(episode)

        #expect(services.downloads.manifest(for: id) != nil)
    }

    // MARK: - Woken for finished downloads

    private func makeManager() -> (DownloadManager, String, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-wake-\(UUID().uuidString)")
        let identifier = "quietcast.tests.wake.\(UUID().uuidString)"
        let manager = DownloadManager(store: DownloadStore(rootDirectory: root), sessionIdentifier: identifier)
        return (manager, identifier, root)
    }

    /// Calling iOS's handler is what lets it suspend the app again, so it has
    /// to come after the delivered files are installed and after the next parts
    /// have been requested. Before this, nothing received the handler at all.
    @Test("The system's handler is called last, after installs and the queue top-up")
    func completesAfterTheWorkIsDone() async {
        let (manager, identifier, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        var order: [String] = []

        #expect(manager.handleBackgroundEvents(forSession: identifier) { order.append("system handler") })
        manager.onBackgroundEventsDelivered = { order.append("queue topped up") }
        // A delivery still installing when the session says it has finished.
        manager.deliveries.track(Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            order.append("file installed")
        })

        await manager.finishBackgroundEvents()

        #expect(order == ["file installed", "queue topped up", "system handler"])
    }

    @Test("Another session's events are not claimed")
    func refusesAnotherSession() {
        let (manager, _, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(!manager.handleBackgroundEvents(forSession: "somebody.else") {})
    }

    @Test("A second wake still finishes the first")
    func secondWakeCompletesTheFirst() async {
        let (manager, identifier, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        var first = 0
        var second = 0
        manager.handleBackgroundEvents(forSession: identifier) { first += 1 }
        manager.handleBackgroundEvents(forSession: identifier) { second += 1 }
        await manager.finishBackgroundEvents()
        #expect(first == 1)
        #expect(second == 1)
    }
}

/// The podcast refresh's wake, when nothing it does is switched on
/// (pre-submission hardening AR6), and its expiry handler (CC2).
@Suite("Podcast refresh wakes")
@MainActor
struct PodcastRefreshWakeTests {

    private actor CountingServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private(set) var signIns = 0
        init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("token") } }
        func authenticate() async throws { signIns += 1 }
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notAuthenticated }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    @Test("A wake with nothing switched on signs in to nothing")
    func idleWakeSignsInToNothing() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(kind: .audiobookshelf, displayName: "Podcasts", baseURL: URL(string: "https://books.example.test")!, username: "jacob")
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: descriptor, libraries: [], server: CountingServer(descriptor: descriptor)))

        let counting = CountingServer(descriptor: descriptor)
        let servers = ServerStore(credentials: credentials, defaults: defaults)
        servers.serverFactory = { _, _, _ in counting }
        // Free, so automatic downloads are off whatever the host's defaults
        // say; announcements are off in a fresh suite.
        let services = AppServices(
            servers: servers,
            player: PlaybackController(),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.wake.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: ProStore(purchases: FakePurchases(owned: false), defaults: defaults)
        )

        #expect(!PodcastBackgroundRefresh.isWanted(by: services))
        #expect(await PodcastBackgroundRefresh.run(services: services) == 0)
        #expect(await counting.signIns == 0, "an idle wake signed in to the server")
        #expect(!services.hasBootstrapped)
    }

    @Test("The expiry handler can be called from a queue that is not the main one")
    func expiryHandlerOffTheMainQueue() async {
        // The handler is made outside the main actor, so nothing about it
        // claims the main queue. The old inline closure did claim it: today's
        // compiler inserts no check for a closure assigned to that property
        // (measured in SIL), so it did not trap, but the claim was false.
        let latch = OnceOnlyLatch()
        let work = Task<Void, Never> {}
        let handler = PodcastBackgroundRefresh.expiryHandler(
            for: PodcastBackgroundRefresh.TaskBox(task: nil),
            cancelling: work,
            latch: latch
        )
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .background).async {
                handler()
                continuation.resume()
            }
        }
        #expect(work.isCancelled)
        #expect(!latch.claim(), "the expiry did not claim completion")
    }
}

/// Siri's Next and Previous wait on the servers only in a process that has
/// never attached them (pre-submission hardening CC4).
@Suite("Transport commands")
@MainActor
struct TransportReadinessTests {

    private actor CountingServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        /// `GET /api/libraries` on a real Audiobookshelf: asked on every attach.
        private(set) var finishRuleFetches = 0
        init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

        func finishRules() async throws -> [MediaKind: FinishRule] {
            finishRuleFetches += 1
            return [:]
        }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("token") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notAuthenticated }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    @Test("A transport command after the servers are attached does not attach them again")
    func noReattachPerCommand() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-transport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob")
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: descriptor, libraries: [], server: CountingServer(descriptor: descriptor)))
        let counting = CountingServer(descriptor: descriptor)
        let servers = ServerStore(credentials: credentials, defaults: defaults)
        servers.serverFactory = { _, _, _ in counting }
        let services = AppServices(
            servers: servers,
            player: PlaybackController(),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.transport.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: .ownedForTesting()
        )

        // A cold process: the first command attaches.
        await services.readyForTransport()
        let afterFirst = await counting.finishRuleFetches
        #expect(afterFirst == 1)

        // Every one after it goes straight through.
        for _ in 0..<3 { await services.readyForTransport() }
        #expect(await counting.finishRuleFetches == afterFirst, "each command attached the servers again")
    }
}

/// The resume decision is made again after waiting for the servers
/// (pre-submission hardening CC5).
@Suite("Resuming after a slow connection")
@MainActor
struct ResumeAfterConnectingTests {

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Void, Never>?
        private var isOpen = false
        private(set) var isWaiting = false

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiter = continuation
                    isWaiting = true
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            isOpen = true
            let waiting = waiter
            waiter = nil
            lock.unlock()
            waiting?.resume()
        }
    }

    private final class OtherAudioSession: AudioSessionControlling, @unchecked Sendable {
        private let lock = NSLock()
        private var otherAudio = false
        var isOtherAudioPlaying: Bool { lock.withLock { otherAudio } }
        func anotherAppStartsPlaying() { lock.withLock { otherAudio = true } }
        func activate(forSpokenWord: Bool) async throws {}
        func deactivate() throws {}
    }

    private actor SlowMusicServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private let gate: Gate
        private let file: URL
        init(descriptor: ServerDescriptor, gate: Gate, file: URL) {
            self.descriptor = descriptor
            self.gate = gate
            self.file = file
        }

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws { await gate.wait() }
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Halflight", duration: 30, timeline: .single(duration: 30, source: .local(file)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notAuthenticated }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    /// §3.92: the developer's car, 2026-11-14. A car says "play" to a process
    /// iOS has just launched for it: no window, no car scene, nothing loaded.
    /// Nothing but `AppServices.init` has run, and the command used to reach
    /// `PlaybackController.resume()`, which does nothing without an item.
    @Test("A car's play, to a process with nothing loaded, carries on with the last queue")
    func remotePlayFromCold() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try TestAudio.makeFiles(count: 1, seconds: 30).urls[0]
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob")
        let open = Gate()
        open.open()
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: descriptor, libraries: [], server: SlowMusicServer(descriptor: descriptor, gate: open, file: file)))
        let servers = ServerStore(credentials: credentials, defaults: defaults)
        servers.serverFactory = { descriptor, _, _ in SlowMusicServer(descriptor: descriptor, gate: open, file: file) }

        // Played three days ago: older than any car trigger would start by
        // itself, and "play" is not a car trigger.
        let lastPlayed = PlaybackSnapshotStore(directory: directory)
        let entry = MediaEntry(id: MediaID(serverID: descriptor.id, kind: .music, remoteID: "tr-1"), role: .track, title: "Halflight")
        lastPlayed.save(PlaybackSnapshot(queue: PlaybackQueue(entries: [entry], startingAt: 0), itemTime: 5, updatedAt: Date().addingTimeInterval(-3 * 24 * 60 * 60)))

        let listening = ListeningSettings(defaults: defaults)
        // Off, to show a press is not governed by "Carry on in the car".
        listening.resumesInCar = false
        let services = AppServices(
            servers: servers,
            player: PlaybackController(session: OtherAudioSession()),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.resume.\(UUID().uuidString)"
            ),
            listening: listening,
            lastPlayed: lastPlayed,
            pro: .ownedForTesting()
        )
        var heldAwake: [String] = []
        services.runInBackground = { name, work in
            heldAwake.append(name)
            Task { await work() }
        }

        // Nothing else: no `prepare()`, no `bootstrap()`, no view.
        #expect(services.player.remotePlay(), "the car was told there was nothing to play")
        for _ in 0..<500 where !services.player.isPlaying {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.player.isPlaying, "play was answered and nothing started")
        #expect(services.player.item?.id == entry.id)
        #expect(heldAwake.count == 1, "the load was not given background time")
        services.player.stop()
    }

    @Test("A play with nothing loaded and nothing saved says so")
    func remotePlayWithNothingSaved() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let services = AppServices(
            servers: ServerStore(credentials: InMemoryCredentialStore(), defaults: defaults),
            player: PlaybackController(session: OtherAudioSession()),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.resume.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: .ownedForTesting()
        )
        #expect(!services.player.remotePlay())
        #expect(services.player.status == .idle)
    }

    @Test("Another app that starts playing while the servers connect is not played over")
    func otherAudioDuringBootstrap() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try TestAudio.makeFiles(count: 1, seconds: 30).urls[0]
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob")
        let gate = Gate()
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: descriptor, libraries: [], server: SlowMusicServer(descriptor: descriptor, gate: Gate(), file: file)))
        let servers = ServerStore(credentials: credentials, defaults: defaults)
        servers.serverFactory = { descriptor, _, _ in SlowMusicServer(descriptor: descriptor, gate: gate, file: file) }

        // The album the driver was in, saved a minute ago and not downloaded.
        let lastPlayed = PlaybackSnapshotStore(directory: directory)
        let entry = MediaEntry(id: MediaID(serverID: descriptor.id, kind: .music, remoteID: "tr-1"), role: .track, title: "Halflight")
        lastPlayed.save(PlaybackSnapshot(queue: PlaybackQueue(entries: [entry], startingAt: 0), itemTime: 5, updatedAt: Date().addingTimeInterval(-60)))

        let listening = ListeningSettings(defaults: defaults)
        listening.resumesInCar = true
        let session = OtherAudioSession()
        let services = AppServices(
            servers: servers,
            player: PlaybackController(session: session),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.resume.\(UUID().uuidString)"
            ),
            listening: listening,
            lastPlayed: lastPlayed,
            pro: .ownedForTesting()
        )

        let resuming = Task { await services.resume(for: .carConnected) }
        while !gate.isWaiting { await Task.yield() }
        // The car connected with nothing else playing; a podcast app starts
        // while the server takes its time.
        session.anotherAppStartsPlaying()
        gate.open()
        let decision = await resuming.value

        #expect(decision.isCue, "\(decision.logDescription)")
        #expect(!services.player.isPlaying, "the other app was played over")
        services.player.stop()
    }
}
