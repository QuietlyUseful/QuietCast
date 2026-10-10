import Foundation
import Testing
@testable import QuietCastCore

/// "I was streaming a podcast, and while I was out on 5G I wanted to download
/// it at the same time. It crashed the app consistently."
///
/// The listener turned "Download over mobile data" on mid-stream, then tapped
/// Download. That switch is the only thing in the app that runs
/// `DownloadManager.setAllowsCellular`, and what that function used to believe
/// it did — throw the background `URLSession` away and build a fresh one with
/// `allowsCellularAccess` flipped — is not something `URLSession` will do.
///
/// A background session is **cached by its identifier**. Asking for one whose
/// identifier Foundation already knows returns the existing object and discards
/// the configuration it was handed, and `invalidateAndCancel()` does not evict
/// it. So the "rebuilt" session was the same object, now invalidated, for the
/// rest of the process — and the preference it was supposed to carry never
/// changed.
///
/// The first two tests exercise `URLSession` itself rather than a stand-in,
/// because the whole finding is about Foundation's real behaviour and no fake
/// reproduces it. Transfers do not run under the simulator's test host —
/// `nsurlsessiond` is unreachable from it — but session identity and
/// configuration are decided in-process, and those are what is under test.
@Suite("Downloading over mobile data")
struct DownloadCellularPreferenceTests {

    private final class Delegate: NSObject, URLSessionDownloadDelegate {
        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {}
    }

    private func makeBackgroundSession(
        identifier: String,
        allowsCellular: Bool,
        delegate: URLSessionDelegate
    ) -> URLSession {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.allowsCellularAccess = allowsCellular
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - What URLSession actually does

    /// The fact the old `setAllowsCellular` was written against, pinned so it
    /// cannot quietly stop being true — and so anyone tempted to rebuild the
    /// session again reads this first.
    @Test("A background identifier is a cache key, not a request for a new session")
    func backgroundSessionsAreCachedByIdentifier() {
        let identifier = "quietcast.tests.cache.\(UUID().uuidString)"
        let delegate = Delegate()

        let first = makeBackgroundSession(identifier: identifier, allowsCellular: false, delegate: delegate)
        defer { first.invalidateAndCancel() }
        let second = makeBackgroundSession(identifier: identifier, allowsCellular: true, delegate: delegate)

        #expect(first === second)
        #expect(
            second.configuration.allowsCellularAccess == false,
            "the second configuration is discarded — asking for cellular changed nothing"
        )
    }

    /// And invalidating first does not help, which is what made the old code
    /// worse than ineffective.
    @Test("invalidateAndCancel does not free the identifier for a fresh session")
    func invalidatingDoesNotFreeTheIdentifier() {
        let identifier = "quietcast.tests.rebuild.\(UUID().uuidString)"
        let delegate = Delegate()

        let original = makeBackgroundSession(identifier: identifier, allowsCellular: false, delegate: delegate)
        original.invalidateAndCancel()
        let rebuilt = makeBackgroundSession(identifier: identifier, allowsCellular: true, delegate: delegate)

        #expect(rebuilt === original, "the replacement is the session that was just invalidated")
        #expect(rebuilt.configuration.allowsCellularAccess == false)
    }

    // MARK: - What the manager does about it

    /// The regression test proper. `DownloadManager` must never depend on
    /// rebuilding its session, because the two tests above show it cannot.
    @Test("The manager's session is permissive, so the preference is never baked into it")
    func managerSessionIsPermissive() async {
        let root = URL.temporaryDirectory.appending(path: "qc-cellular-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let downloads = await DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.manager.\(UUID().uuidString)",
            allowsCellular: false
        )

        // Wi-Fi only is the default, and it must *not* be expressed by
        // forbidding cellular on a session that can then never be changed.
        #expect(await downloads.sessionAllowsCellularAccess == true)
        #expect(await downloads.allowsCellular == false)

        await downloads.setAllowsCellular(true)

        #expect(await downloads.sessionAllowsCellularAccess == true)
        #expect(await downloads.allowsCellular == true)

        // The session must still be live. `didBecomeInvalidWithError` arrives
        // asynchronously, so this waits rather than reading straight back — a
        // check made immediately would pass against the old code too.
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            #expect(
                await downloads.hasInvalidatedSession == false,
                "the download session was invalidated; every later download tap creates a task on a dead session"
            )
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Turning it back off has to stop what is running, and must not leave
    /// resume data behind that would carry the old permission back in.
    @Test("Turning mobile downloads off leaves nothing that could resume on cellular")
    func turningItOffDropsCellularResumeData() async {
        let root = URL.temporaryDirectory.appending(path: "qc-cellular-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(
            serverID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            kind: .podcast,
            remoteID: "ep-1"
        )
        await store.save(
            DownloadManifest(
                id: id,
                title: "An episode",
                parts: [DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3")]
            )
        )
        await store.saveResumeData(Data([1, 2, 3, 4]), forPart: 0, of: id)
        _ = await store.updatePart(0, of: id, state: .downloading(fractionCompleted: 0.4))

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.off.\(UUID().uuidString)",
            allowsCellular: true
        )
        await downloads.setAllowsCellular(false)

        #expect(await downloads.allowsCellular == false)
        // Back to pending, so a later Wi-Fi pass picks it up…
        let state = await store.manifest(for: id)?.parts.first?.state
        #expect(state == .pending)
        // …and starting fresh, with a request that carries the new preference.
        #expect(await store.resumeData(forPart: 0, of: id) == nil)
    }
}

/// One tap, one task.
///
/// From a real device log: tapping Download on an episode whose row showed an
/// error produced `Started part 0 task 3`, `task 4`, `task 5`, `task 6` for the
/// same part, then four `Installed part 0 as part-0.mp3, 106126586 bytes` lines
/// — 424MB fetched over the network for one 106MB file, each copy written over
/// the one before while that very item was playing. A second episode, queued by
/// the auto-downloader while the watchdog was restarting it, did the same thing
/// with two tasks.
///
/// `retry` and `retryStalledDownloads` each guarded against this; `download`
/// did not, and `download` is what a tap calls.
@Suite("One task per part")
struct DownloadDuplicateTaskTests {

    /// Counts what actually reached the server, and is slow on purpose: the
    /// window a duplicate slips through is the round trip spent building the
    /// request, so a stub that answers instantly cannot show the bug.
    private actor CountingServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private var requests = 0

        init() {
            descriptor = ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Counting",
                baseURL: URL(string: "https://media.example.test")!,
                username: "jacob"
            )
        }

        func downloadRequestCount() -> Int { requests }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(
                id: id,
                title: "An episode",
                timeline: .single(duration: 60, source: .remote(descriptor.baseURL))
            )
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            requests += 1
            try? await Task.sleep(for: .milliseconds(300))
            return URLRequest(url: descriptor.baseURL)
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func makeID() -> MediaID {
        MediaID(
            serverID: UUID(uuidString: "99999999-2222-3333-4444-555555555555")!,
            kind: .podcast,
            remoteID: "ep-dupe"
        )
    }

    @Test("Four taps on Download start one transfer, not four", .timeLimit(.minutes(1)))
    func repeatedTapsStartOneTask() async {
        let root = URL.temporaryDirectory.appending(path: "qc-dupe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DownloadStore(rootDirectory: root)
        let server = CountingServer()
        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.dupe.\(UUID().uuidString)"
        )
        await downloads.attach(servers: [.podcast: server])

        let id = makeID()
        let item = try? await server.playbackItem(for: id)
        guard let item else {
            Issue.record("no item")
            return
        }

        // Four taps, as fast as a finger can manage them on a row that looks
        // like it is doing nothing.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { await downloads.download(item) }
            }
        }

        #expect(
            await server.downloadRequestCount() == 1,
            "each duplicate becomes another task writing the same file"
        )
    }

    /// The consequence that made the error unclearable. Every start records an
    /// attempt, and `maximumStartAttempts` is 3 — so four duplicates spent the
    /// whole budget at once, after which the retry pass stamped the part
    /// `failed("Couldn't start after 3 attempts.")`. Asking again spawned four
    /// more and burned the fresh budget just as fast.
    @Test("Duplicate taps do not spend the part's attempt budget", .timeLimit(.minutes(1)))
    func duplicateTapsDoNotBurnAttempts() async {
        let root = URL.temporaryDirectory.appending(path: "qc-dupe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DownloadStore(rootDirectory: root)
        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.attempts.\(UUID().uuidString)"
        )
        let server = CountingServer()
        await downloads.attach(servers: [.podcast: server])

        let id = makeID()
        let item = try? await server.playbackItem(for: id)
        guard let item else {
            Issue.record("no item")
            return
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { await downloads.download(item) }
            }
        }

        let attempts = await store.attemptCount(forPart: 0, of: id)
        #expect(
            attempts < DownloadManager.maximumStartAttempts,
            "one ask must not exhaust the budget that decides the part has failed"
        )
    }
}

/// Deleting a download while another is running.
///
/// "Whilst it was downloading the broken episode, I wanted to delete an older
/// downloaded podcast episode and it refused and didn't do it."
///
/// `DownloadStore` is an actor and `persist()` encodes **every** manifest and
/// writes it atomically. `updatePart` called it on every progress callback, and
/// `didWriteData` fires many times a second per transfer — so the actor spent a
/// download doing continuous disk writes, and anything else needing it waited.
@Suite("The store under download progress")
struct DownloadProgressWritePressureTests {

    private func makeID(_ remote: String) -> MediaID {
        MediaID(
            serverID: UUID(uuidString: "77777777-2222-3333-4444-555555555555")!,
            kind: .podcast,
            remoteID: remote
        )
    }

    @Test("Progress ticks do not rewrite the manifest file")
    func progressTicksDoNotPersist() async throws {
        let root = URL.temporaryDirectory.appending(path: "qc-pressure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        let id = makeID("ep-progress")
        await store.save(
            DownloadManifest(
                id: id,
                title: "An episode",
                parts: [DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3")]
            )
        )

        // The transition into `.downloading` is a real change and is written.
        _ = await store.updatePart(0, of: id, state: .downloading(fractionCompleted: 0.01))
        // `DownloadStore` appends its own folder to whatever base it is given.
        let manifestFile = root
            .appending(path: "QuietCastDownloads", directoryHint: .isDirectory)
            .appending(path: "manifests.json")
        guard FileManager.default.fileExists(atPath: manifestFile.path) else {
            Issue.record("expected a manifest file at \(manifestFile.lastPathComponent)")
            return
        }
        let afterFirst = try FileManager.default
            .attributesOfItem(atPath: manifestFile.path)[.modificationDate] as? Date

        try await Task.sleep(for: .milliseconds(1100))

        // Everything after it is a progress tick, and must not touch the disk.
        for step in 2...40 {
            _ = await store.updatePart(
                0, of: id,
                state: .downloading(fractionCompleted: Double(step) / 40),
                downloadedBytes: Int64(step) * 1_000_000
            )
        }
        let afterTicks = try FileManager.default
            .attributesOfItem(atPath: manifestFile.path)[.modificationDate] as? Date
        #expect(afterFirst == afterTicks, "39 progress ticks rewrote the whole manifest file")

        // …while the screen still sees every byte of it.
        #expect(await store.manifest(for: id)?.parts.first?.downloadedBytes == 40_000_000)

        // And a real transition is still written the moment it happens.
        _ = await store.updatePart(0, of: id, state: .completed, downloadedBytes: 40_000_000)
        let afterCompletion = try FileManager.default
            .attributesOfItem(atPath: manifestFile.path)[.modificationDate] as? Date
        #expect(afterCompletion != afterTicks, "completion must survive a relaunch")
    }
}
