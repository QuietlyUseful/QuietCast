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
        func entry(for id: MediaID) async throws -> MediaEntry { MediaEntry(id: id, role: .episode, title: "Episode") }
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

    /// The setting, the servers and the rule joined up (§3.104): each has its
    /// own tests, and things here have been built and never called before.
    @Test("What is next is kept from a wake with no window, when that is on")
    func keepsWhatIsNext() async throws {
        let (services, descriptor, directory) = try await coldServices()
        let standard = PlatformDefaults.standard
        let before = standard.bool(forKey: PreferenceKey.keepsNextListen)
        defer {
            standard.set(before, forKey: PreferenceKey.keepsNextListen)
            try? FileManager.default.removeItem(at: directory)
        }
        let id = MediaID(serverID: descriptor.id, kind: .podcast, remoteID: "show-\(UUID().uuidString)", subID: "ep")
        services.progress.record(id, position: 600, duration: 3_600)

        standard.set(false, forKey: PreferenceKey.keepsNextListen)
        await services.prepareForBackgroundWork()
        #expect(await services.keepNextListen() == 0)

        standard.set(true, forKey: PreferenceKey.keepsNextListen)
        #expect(PodcastRefresh.isWanted(by: services))
        await services.keepNextListen()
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
        private var inCar = false
        /// A car is the output, which is all the player knows of one.
        func aCarIsTheOutput() { lock.withLock { inCar = true } }
        var phoneSetsVolume: Bool { lock.withLock { !inCar } }
        private var refuses = false
        struct Refused: Error {}
        /// What iOS says to a process with no window once the moment its
        /// remote command gave it has passed.
        func theSystemStopsAllowingPlayback() { lock.withLock { refuses = true } }
        func activate(forSpokenWord: Bool) async throws {
            if lock.withLock({ refuses }) { throw Refused() }
        }
        func deactivate() throws {}
    }

    /// What the server holds of the listener's places, and what it is sent.
    private final class Places: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [RemoteProgress] = []
        private var sent: [LocalProgress] = []
        var remote: [RemoteProgress] {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
        var pushed: [LocalProgress] { lock.withLock { sent } }
        func push(_ progress: [LocalProgress]) { lock.withLock { sent += progress } }
        /// How many times the server was sent anything, heard or not.
        private var tries = 0
        var attempts: Int { lock.withLock { tries } }
        func tried() { lock.withLock { tries += 1 } }
        /// No signal: what is sent does not arrive.
        private var deaf = false
        var refusesWhatIsSent: Bool {
            get { lock.withLock { deaf } }
            set { lock.withLock { deaf = newValue } }
        }
    }

    private actor SlowMusicServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private let gate: Gate
        private let file: URL
        private let places: Places?
        init(descriptor: ServerDescriptor, gate: Gate, file: URL, places: Places? = nil) {
            self.descriptor = descriptor
            self.gate = gate
            self.file = file
            self.places = places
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
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { places?.remote ?? [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {
            places?.tried()
            if places?.refusesWhatIsSent == true { throw ServerError.network(detail: "no signal") }
            places?.push(progress)
        }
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

    /// A book server and one saved queue: the book, 30 seconds long, last
    /// played ten hours ago. `finished` says whether it carries the mark.
    private func servicesHoldingABook(
        finished: Bool, position: TimeInterval = 30, answering gate: Gate? = nil,
        session: OtherAudioSession = OtherAudioSession(), places: Places? = nil
    ) async throws -> (services: AppServices, entry: MediaEntry, directory: URL) {
        let directory = URL.temporaryDirectory.appending(path: "qc-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = try TestAudio.makeFiles(count: 1, seconds: 30).urls[0]
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob")
        let open = Gate()
        open.open()
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: descriptor, libraries: [], server: SlowMusicServer(descriptor: descriptor, gate: open, file: file)))
        let servers = ServerStore(credentials: credentials, defaults: defaults)
        // This launch's server answers when `gate` opens: a garage, a car park.
        servers.serverFactory = { descriptor, _, _ in SlowMusicServer(descriptor: descriptor, gate: gate ?? open, file: file, places: places) }

        let entry = MediaEntry(id: MediaID(serverID: descriptor.id, kind: .audiobook, remoteID: "bk-1"), role: .book, title: "The Long Corridor")
        let lastPlayed = PlaybackSnapshotStore(directory: directory)
        lastPlayed.save(PlaybackSnapshot(queue: PlaybackQueue(entries: [entry], startingAt: 0), itemTime: position, updatedAt: Date().addingTimeInterval(-10 * 60 * 60)))

        let progress = ProgressCoordinator(store: ProgressStore(directory: directory))
        if finished {
            await progress.setFinished(true, for: entry.id, duration: 30)
        } else {
            progress.record(entry.id, position: position, duration: 30)
        }
        let services = AppServices(
            servers: servers,
            player: PlaybackController(session: session),
            progress: progress,
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "quietcast.tests.resume.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: lastPlayed,
            pro: .ownedForTesting()
        )
        return (services, entry, directory)
    }

    /// Audit of 1.3, F1. The book was finished on the drive home; overnight
    /// iOS closed the app; in the morning the car says "play". The guard in
    /// `remotePlay()` for a finished book lives in the process that finished
    /// it, and this is not that process: the book started again from 0:00 and
    /// the first position recorded took its finished mark off, here and on
    /// the server.
    @Test("A car's play, to a process with nothing loaded, does not start a finished book over")
    func remotePlayFromColdOnAFinishedBook() async throws {
        let (services, entry, directory) = try await servicesHoldingABook(finished: true)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        #expect(services.progress.progress(for: entry.id)?.isFinished == true, "setup: the book is not recorded as finished")

        var work: Task<Void, Never>?
        services.runInBackground = { _, body in work = Task { await body() } }
        services.player.remotePlay()
        await work?.value
        // Long enough for a play that was going to start to have recorded a place.
        try? await Task.sleep(for: .milliseconds(700))

        #expect(!services.player.isPlaying, "a finished book was started again, at \(services.player.itemTime)s")
        #expect(services.player.item == nil, "and loaded, where the next press would start it")
        #expect(services.progress.progress(for: entry.id)?.isFinished == true, "the finished mark was taken off")
    }

    /// The same book, in a process that is alive: opening the app cues the
    /// newest queue, and a finished book is cued at its beginning. The car's
    /// play then reaches a loaded item, which `remotePlay()` used to resume.
    @Test("A car's play does not start over a finished book the app has cued, and the app's own button does")
    func remotePlayOnAFinishedBookThatIsCued() async throws {
        let (services, entry, directory) = try await servicesHoldingABook(finished: true)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }

        await services.resume(for: .appOpened)
        #expect(services.player.item?.id == entry.id, "setup: opening the app did not cue the book")
        #expect(!services.player.isPlaying)

        services.player.remotePlay()
        try? await Task.sleep(for: .milliseconds(700))
        #expect(!services.player.isPlaying, "a finished book was started again, at \(services.player.itemTime)s")
        #expect(services.progress.progress(for: entry.id)?.isFinished == true, "the finished mark was taken off")

        // Listening again is the listener's to choose, with the app's button.
        services.player.resume()
        for _ in 0..<300 where !services.player.isPlaying {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.player.isPlaying, "the app's own play button no longer plays a finished book")
    }

    /// The developer's drive, 2026-12-26 (§3.107). Declining left the car to
    /// whatever iOS had underneath: the press after it started Apple Music.
    /// With an episode part way through, the press plays that, in a process
    /// with nothing loaded and in one where the app has cued the finished book.
    @Test("A car's play on a finished book carries on with the episode that is part way through", arguments: [false, true])
    func remotePlayOnAFinishedBookGoesOnToWhatIsPartHeard(cuedFirst: Bool) async throws {
        let (services, book, directory) = try await servicesHoldingABook(finished: true)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        let episode = MediaEntry(id: MediaID(serverID: book.id.serverID, kind: .podcast, remoteID: "ep-40"), role: .episode, title: "Episode 40")
        services.lastPlayed.save(PlaybackSnapshot(
            queue: PlaybackQueue(entries: [episode], startingAt: 0), itemTime: 8,
            updatedAt: Date().addingTimeInterval(-30 * 60 * 60)
        ))
        services.progress.record(episode.id, position: 8, duration: 30)

        if cuedFirst {
            await services.resume(for: .appOpened)
            #expect(services.player.item?.id == book.id, "setup: opening the app did not cue the book")
        }
        var work: Task<Void, Never>?
        services.runInBackground = { _, body in work = Task { await body() } }
        #expect(services.player.remotePlay())
        for _ in 0..<500 where !(services.player.isPlaying && services.player.item?.id == episode.id) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(services.player.isPlaying, "the car's play was answered with silence")
        #expect(services.player.item?.id == episode.id, "and not with the episode part way through")
        #expect(services.progress.progress(for: book.id)?.isFinished == true, "the finished mark was taken off the book")
        _ = work
    }

    /// CarPlay Simulator, 2026-12-26 (§3.107): paused with the wheel, left
    /// for the map, back to QuietCast 32 seconds later, and the book started.
    /// Every return to the app on the car's screen is the scene connecting.
    @Test("Coming back to the app on the car's screen does not start what the driver paused")
    func aCarCarriesOnOnce() async throws {
        let session = OtherAudioSession()
        session.aCarIsTheOutput()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 10, session: session)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }

        let saved = try #require(services.lastPlayed.resumables.first)
        #expect(await services.resume(for: .carConnected) == .play(.saved(saved)))
        try #require(await eventually { services.player.isPlaying }, "setup: the car did not carry on the first time")
        services.player.pause()

        let again = await services.resume(for: .carConnected)
        #expect(again == .cue(.loaded(entry.id)), "the car's second connection was answered \(again.logDescription)")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!services.player.isPlaying, "what the driver paused was started again")
    }

    /// The same, in a process the car's own "play" launched: the scene that
    /// connects when the driver opens the app is the first that process sees.
    @Test("Nor after a car's play started it and the driver paused")
    func aCarThatSaidPlayHasHadItsTurn() async throws {
        let session = OtherAudioSession()
        session.aCarIsTheOutput()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 10, session: session)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        services.runInBackground = { _, body in Task { await body() } }

        services.player.remotePlay()
        try #require(await eventually { services.player.isPlaying }, "setup: the car's play did not start the book")
        services.player.pause()

        let decision = await services.resume(for: .carConnected)
        #expect(decision == .cue(.loaded(entry.id)), "the car's scene was answered \(decision.logDescription)")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!services.player.isPlaying, "what the driver paused was started again")
    }

    // MARK: - §3.108: a cue and another device, and a pause with no window

    /// Developer's iPhone, 2026-12-26. The app opens and cues the last book
    /// from the phone's own record: nothing has been handed a server yet, so
    /// nothing could ask one. The servers attach a moment later and the pull
    /// left the loaded item out, as it must for one that is playing. A place
    /// reached on another device never arrived, Play started from the old
    /// one, and the first position reported wrote it over the newer.
    @Test("A book cued before the server answered moves to the place another device reached")
    func aCueTakesTheServersNewerPlace() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        places.remote = [RemoteProgress(id: entry.id, position: 20, duration: 30, isFinished: false, updatedAt: Date().addingTimeInterval(5))]

        let decision = await services.resume(for: .appOpened)
        try #require(decision.isCue, "setup: opening the app was answered \(decision.logDescription)")
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        try #require(abs(services.player.itemTime - 5) < 1, "setup: cued at \(services.player.itemTime), not the phone's own place")

        // What the phone's window does next, and a car's scene.
        await services.serversDidChange()
        #expect(await eventually { abs(services.player.itemTime - 20) < 1 }, "the cue stayed at \(services.player.itemTime)s with the server at 20s")
        #expect(!services.player.isPlaying, "moving the cue started it")
        #expect(services.player.isOnlyCued)
    }

    /// And when the other device finished it: the cue goes to the start, as
    /// a finished book opens, and the mark stays.
    @Test("A book cued before the server answered, and finished elsewhere, stays finished")
    func aCueTakesAFinishElsewhere() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        places.remote = [RemoteProgress(id: entry.id, position: 30, duration: 30, isFinished: true, updatedAt: Date().addingTimeInterval(5))]

        _ = await services.resume(for: .appOpened)
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        await services.serversDidChange()

        #expect(await eventually { services.progress.progress(for: entry.id)?.isFinished == true }, "the phone did not take the finish")
        #expect(await eventually { services.player.itemTime < 1 }, "the cue stayed at \(services.player.itemTime)s")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(services.progress.progress(for: entry.id)?.isFinished == true, "the cue took the finish off again")
    }

    /// What that must not cost: the rule the pull had, for what is playing.
    @Test("A book being listened to is not moved by what the server says")
    func whatIsPlayingKeepsItsPlace() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        places.remote = [RemoteProgress(id: entry.id, position: 20, duration: 30, isFinished: false, updatedAt: Date().addingTimeInterval(60))]

        _ = await services.resume(for: .appOpened)
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        services.player.resume()
        try #require(await eventually { services.player.isPlaying }, "setup: the book did not start")

        await services.serversDidChange()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(services.player.itemTime < 15, "what was playing jumped to \(services.player.itemTime)s")
        #expect((services.progress.progress(for: entry.id)?.position ?? 0) < 15, "the server's place replaced the one being listened to")
    }

    // MARK: - §3.109: a book paused here and carried on elsewhere

    /// Cues the book, plays a little of it and pauses: listened to here, and
    /// not at this moment. Returns where it was paused.
    private func playAndPause(_ services: AppServices, _ entry: MediaEntry) async throws -> TimeInterval {
        _ = await services.resume(for: .appOpened)
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        await services.serversDidChange()
        services.player.resume()
        try #require(await eventually { services.player.isPlaying && services.player.itemTime > 5.4 }, "setup: the book did not play on")
        services.player.pause()
        try #require(!services.player.isOnlyCued && services.player.isPaused, "setup: not paused")
        return services.player.itemTime
    }

    /// The developer's decision, 2026-12-26. A book paused on the phone and
    /// left loaded, then listened to on another device, carried on from the
    /// phone's old place: it is not a cue, so every pull left it out.
    @Test("A book paused here moves to the place another device reached, and stays paused")
    func aPausedBookTakesTheServersNewerPlace() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        let paused = try await playAndPause(services, entry)
        try #require(
            await eventually(within: 3) { places.pushed.contains { $0.id == entry.id && abs($0.position - paused) < 0.2 } },
            "setup: the pause was not sent"
        )

        places.remote = [RemoteProgress(id: entry.id, position: 20, duration: 30, isFinished: false, updatedAt: Date().addingTimeInterval(60))]
        await services.progress.refreshAll(force: true)
        #expect(await eventually { abs(services.player.itemTime - 20) < 1 }, "what was paused stayed at \(services.player.itemTime)s with the server at 20s")
        #expect(!services.player.isPlaying, "moving it started it")
        #expect(services.player.status == .paused)
        #expect(services.player.isOnlyCued, "a place nobody has listened from here is still reported as the phone's")
    }

    /// Developer's iPhone, 2026-12-26, the first build with the rule above.
    /// A podcast paused in the car was finished "on another device"; the
    /// phone took the mark and put the paused episode at its start. Then a
    /// book was chosen, the episode reported the place it was leaving, zero
    /// and not finished, and the server's mark was gone.
    @Test("A book paused here and finished elsewhere keeps the mark when the player moves on")
    func aPauseFinishedElsewhereStaysFinished() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        let paused = try await playAndPause(services, entry)
        try #require(
            await eventually(within: 3) { places.pushed.contains { $0.id == entry.id && abs($0.position - paused) < 0.2 } },
            "setup: the pause was not sent"
        )
        let sentBefore = places.pushed.count

        places.remote = [RemoteProgress(id: entry.id, position: 30, duration: 30, isFinished: true, updatedAt: Date().addingTimeInterval(60))]
        await services.progress.refreshAll(force: true)
        try #require(await eventually { services.progress.progress(for: entry.id)?.isFinished == true }, "setup: the phone did not take the finish")
        try #require(await eventually { services.player.itemTime < 1 }, "setup: the paused book stayed at \(services.player.itemTime)s")

        // Something else is chosen, or the player is put away.
        services.player.stop()
        try? await Task.sleep(for: .milliseconds(300))
        await services.progress.flush()
        #expect(services.progress.progress(for: entry.id)?.isFinished == true, "leaving the book took the finish off on the phone")
        let sentSince = places.pushed.dropFirst(sentBefore).filter { $0.id == entry.id }
        #expect(sentSince.isEmpty, "the server was sent \(sentSince.map { "\($0.position)s finished \($0.isFinished)" }) for a book nobody listened to")
    }

    /// What that must not cost. The server sends the phone's own pause back
    /// with the same place and a later date; taken for another place, it
    /// would put the player at that place less the rewind for however long
    /// ago it was, at every pull.
    @Test("The server's echo of the phone's own pause moves nothing")
    func theEchoOfAPauseMovesNothing() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        let paused = try await playAndPause(services, entry)
        try #require(
            await eventually(within: 3) { places.pushed.contains { $0.id == entry.id && abs($0.position - paused) < 0.2 } },
            "setup: the pause was not sent"
        )
        var told = 0
        let tell = services.progress.onCueOutdated
        services.progress.onCueOutdated = { id in
            told += 1
            tell?(id)
        }

        places.remote = [RemoteProgress(id: entry.id, position: paused, duration: 30, isFinished: false, updatedAt: Date().addingTimeInterval(60))]
        await services.progress.refreshAll(force: true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(told == 0, "the phone's own pause, sent back, was taken for another place")
        #expect(abs(services.player.itemTime - paused) < 0.01, "paused at \(paused)s, now at \(services.player.itemTime)s")
    }

    /// And the two clocks. The server dates a record when it arrives, by its
    /// own clock, so an older place can carry a later date than a pause made
    /// a moment ago with no signal. A place the server has not been sent is
    /// the phone's to keep.
    @Test("A book paused with no signal keeps its place, whatever date the server's older one carries")
    func aPauseTheServerHasNotHeardIsKept() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        places.refusesWhatIsSent = true
        let paused = try await playAndPause(services, entry)
        var owed = 0
        for _ in 0..<30 where owed == 0 {
            owed = await services.progress.waitingToSend()
            if owed == 0 { try? await Task.sleep(for: .milliseconds(100)) }
        }
        try #require(owed > 0, "setup: nothing is owed to the server")

        places.remote = [RemoteProgress(id: entry.id, position: 2, duration: 30, isFinished: false, updatedAt: Date().addingTimeInterval(600))]
        await services.progress.refreshAll(force: true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(abs(services.player.itemTime - paused) < 0.01, "paused at \(paused)s, moved to \(services.player.itemTime)s by a place the phone had already passed")
        #expect(abs((services.progress.progress(for: entry.id)?.position ?? 0) - paused) < 0.2, "the phone's unsent place was replaced")
        #expect(await services.progress.waitingToSend() > 0, "what was owed to the server was forgotten")
    }

    /// Developer's iPhone, 2026-12-26: a car's Pause to a process with no
    /// window. iOS suspended it eight seconds later; the push was due in
    /// fifteen, and the server stayed fourteen seconds short of the phone
    /// until the app was next opened.
    @Test("A pause is sent to the server at once, with background time")
    func aPauseIsSentAtOnce() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        var heldAwake: [String] = []
        services.runInBackground = { name, body in
            heldAwake.append(name)
            Task { await body() }
        }

        _ = await services.resume(for: .appOpened)
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        await services.serversDidChange()
        services.player.resume()
        try #require(await eventually { services.player.isPlaying && services.player.itemTime > 5.4 }, "setup: the book did not play on")

        services.player.pause()
        let paused = services.player.itemTime
        #expect(
            await eventually(within: 3) { places.pushed.contains { $0.id == entry.id && abs($0.position - paused) < 0.2 } },
            "three seconds after a pause at \(paused)s the server had been sent \(places.pushed.map(\.position))"
        )
        #expect(heldAwake.contains("Send a paused position"), "the push was not given background time: \(heldAwake)")
    }

    /// §3.113: the last pause of a drive, 2026-12-27. The save was refused as
    /// the car disconnected and the network changed under it, the retry was
    /// a timer, and iOS suspended the app: the server stayed 2 minutes 36
    /// seconds behind until the app was next opened.
    @Test("A pause the server did not hear is sent again a moment later, in the same background time")
    func aPauseNotHeardIsSentAgain() async throws {
        let places = Places()
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 5, places: places)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        services.runInBackground = { _, body in Task { await body() } }

        _ = await services.resume(for: .appOpened)
        try #require(await eventually { services.player.item?.id == entry.id && services.player.status == .paused }, "setup: the book was not cued")
        await services.serversDidChange()
        services.player.resume()
        try #require(await eventually { services.player.isPlaying && services.player.itemTime > 5.4 }, "setup: the book did not play on")

        places.refusesWhatIsSent = true
        let before = places.attempts
        services.player.pause()
        let paused = services.player.itemTime
        try #require(await eventually { places.attempts > before }, "setup: the pause was not sent at all")
        // The phone is on the next network now.
        places.refusesWhatIsSent = false

        #expect(
            await eventually(within: 5) { places.pushed.contains { $0.id == entry.id && abs($0.position - paused) < 0.2 } },
            "five seconds after a pause at \(paused)s the server had been sent \(places.pushed.map(\.position)) in \(places.attempts - before) tries"
        )
    }

    /// What the two above must not cost. A server's rule marks a book finished
    /// some seconds before its end, so a book paused in its last minute for
    /// fuel carries the mark and is still part way through its last words.
    @Test("A car's play carries on a book paused in its last seconds, finished mark or not")
    func remotePlayNearTheEndCarriesOn() async throws {
        let (services, entry, directory) = try await servicesHoldingABook(finished: false, position: 10)
        defer { services.player.stop(); try? FileManager.default.removeItem(at: directory) }

        await services.resume(for: .listenerAsked)
        for _ in 0..<300 where !services.player.isPlaying {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.player.isPlaying, "setup: the book did not start")
        services.player.seek(to: 24)
        services.player.pause()
        await services.progress.setFinished(true, for: entry.id, duration: 30)
        #expect(services.progress.progress(for: entry.id)?.isFinished == true)

        services.player.remotePlay()
        for _ in 0..<300 where !services.player.isPlaying {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.player.isPlaying, "the last seconds of the book were refused")
        #expect(services.player.itemTime >= 20, "and it started somewhere else: \(services.player.itemTime)s")
    }

    // MARK: - A book that is not on the phone, and a server out of reach (audit of 1.3, F8)

    /// A cold process, a book that has to be streamed, and a server that does
    /// not answer until `gate` opens. The waits are shortened: the real ones
    /// are three, five and fifteen seconds.
    private func coldStreamedBook(
        answering gate: Gate, session: OtherAudioSession = OtherAudioSession()
    ) async throws -> (services: AppServices, entry: MediaEntry, directory: URL) {
        let made = try await servicesHoldingABook(finished: false, position: 12, answering: gate, session: session)
        made.services.remotePlayReadiness = .milliseconds(50)
        made.services.serverPatience = .milliseconds(100)
        made.services.servers.playbackPatience = .milliseconds(200)
        return made
    }

    private func eventually(within seconds: Double = 4, _ condition: () -> Bool) async -> Bool {
        let tries = Int(seconds * 50)
        for _ in 0..<tries {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The resume waited on `bootstrap()`, which waits on `connectAll()`,
    /// which waits two minutes for a server it cannot find. Nothing played,
    /// nothing was said, and the driver's only way forward was the screen.
    @Test("A car's play for a book that is not on the phone gives up on a server that does not answer, and says so")
    func remotePlayDoesNotWaitForEver() async throws {
        let gate = Gate()
        let (services, _, directory) = try await coldStreamedBook(answering: gate)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }

        services.player.remotePlay()

        #expect(await eventually { services.player.status.isFailed }, "still waiting for the server, with nothing said")
        #expect(!services.player.isPlaying)
        // The queue is kept, so the next press tries again.
        #expect(services.player.queue.current != nil)
    }

    @Test("And it starts, once, from its place, when the server answers soon after")
    func remotePlayIsTriedAgainWhenTheServerReturns() async throws {
        let gate = Gate()
        let (services, entry, directory) = try await coldStreamedBook(answering: gate)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        var work: Task<Void, Never>?
        services.runInBackground = { _, body in work = Task { await body() } }

        services.player.remotePlay()
        try #require(await eventually { services.player.status.isFailed }, "setup: the play did not give up")
        #expect(services.player.isWaitingForServer())

        // The car leaves the car park.
        gate.open()

        #expect(await eventually { services.player.isPlaying }, "nothing tried again when the server came back")
        #expect(services.player.item?.id == entry.id)
        #expect(services.player.itemTime >= 10, "it started from \(services.player.itemTime)s, not from its place")
        // And the background time that was held for it is given back.
        let held = work
        #expect(await AppServices.answer(within: .seconds(2)) { await held?.value } != nil, "the background work never ended")
    }

    /// iPhone, 2026-12-26 (§3.107). The server answered thirty seconds after
    /// the play gave up, in a process with no window; iOS refused it the audio
    /// session, and the player said "playing" over silence from then on.
    @Test("When the server answers and the system will not let it sound, it is left paused and ready")
    func remotePlayTriedAgainWithoutASession() async throws {
        let gate = Gate()
        let session = OtherAudioSession()
        let (services, entry, directory) = try await coldStreamedBook(answering: gate, session: session)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        var work: Task<Void, Never>?
        services.runInBackground = { _, body in work = Task { await body() } }

        services.player.remotePlay()
        try #require(await eventually { services.player.status.isFailed }, "setup: the play did not give up")
        session.theSystemStopsAllowingPlayback()
        gate.open()

        #expect(await eventually { services.player.item?.id == entry.id }, "nothing was loaded when the server came back")
        #expect(await eventually { services.player.status == .paused }, "it is \(services.player.status), without an audio session")
        #expect(!services.player.isPlaying)
        // Which is what the next thing to ask is told.
        let decision = await services.resume(for: .carConnected)
        #expect(decision != .declined(.alreadyPlaying), "a silent player answered that it was already playing")
        let held = work
        #expect(await AppServices.answer(within: .seconds(2)) { await held?.value } != nil, "the background work never ended")
    }

    /// iOS says the time is up by cancelling the work (`BackgroundTime`). The
    /// resume was an unstructured task awaited by its value, which does not
    /// hear that: it lived on and played whenever the server finally answered,
    /// with the phone in a pocket.
    @Test("A car's play does not start after its time is up", arguments: [30, 500])
    func remotePlayDoesNotStartAfterItsWindow(millisecondsIn: Int) async throws {
        let gate = Gate()
        let (services, _, directory) = try await coldStreamedBook(answering: gate)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        // The second case is cut off inside the load itself.
        services.servers.playbackPatience = .seconds(5)
        var work: Task<Void, Never>?
        services.runInBackground = { _, body in work = Task { await body() } }

        services.player.remotePlay()
        try? await Task.sleep(for: .milliseconds(millisecondsIn))
        let cutOff = work
        cutOff?.cancel()
        #expect(await AppServices.answer(within: .seconds(2)) { await cutOff?.value } != nil, "the work did not stop when its time was up")

        gate.open()
        try? await Task.sleep(for: .milliseconds(700))

        #expect(!services.player.isPlaying, "it started by itself after its time was up")
        #expect(!services.player.isWaitingForServer())
    }

    @Test("It is not tried again once the listener has done something else")
    func remotePlayIsNotTriedAgainAfterAPause() async throws {
        let gate = Gate()
        let (services, _, directory) = try await coldStreamedBook(answering: gate)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }

        services.player.remotePlay()
        try #require(await eventually { services.player.status.isFailed }, "setup: the play did not give up")
        services.player.pause()

        gate.open()
        try? await Task.sleep(for: .milliseconds(700))

        #expect(!services.player.isPlaying)
    }

    @Test("Nor when the server takes too long to come back")
    func remotePlayIsNotTriedAgainLate() async throws {
        let gate = Gate()
        let (services, _, directory) = try await coldStreamedBook(answering: gate)
        defer { gate.open(); services.player.stop(); try? FileManager.default.removeItem(at: directory) }
        services.player.serverReturnWindow = 0.2

        services.player.remotePlay()
        try #require(await eventually { services.player.status.isFailed }, "setup: the play did not give up")
        try? await Task.sleep(for: .milliseconds(400))

        gate.open()
        try? await Task.sleep(for: .milliseconds(700))

        #expect(!services.player.isPlaying, "it started by itself long after it was asked for")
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
