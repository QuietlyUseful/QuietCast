import Foundation
import Testing
@testable import QuietCastCore

/// How many parts may fetch at once.
///
/// **The bug this pins.** `CollectionDetailView.downloadAll` loops every track
/// of a playlist and calls `download` on each; `start` created a task and
/// resumed it immediately, and nothing anywhere asked how many were already
/// running. A real device log shows `Started part 0 task 1` through `task 62` —
/// sixty-two FLAC files, 13MB to 142MB, roughly two gigabytes opened against one
/// self-hosted server at once, while the listener was trying to stream from that
/// same server.
///
/// The existing `startingParts`/`inFlight` guards answer a different question —
/// "is *this part* already being fetched?" — and answered it correctly
/// throughout: sixty-two tracks produced sixty-two tasks, one each. The missing
/// limit is global.
@Suite("Download concurrency")
struct DownloadConcurrencyTests {

    /// A server whose `downloadRequest` can be made to hold, so a slot stays
    /// occupied for as long as a test needs it to.
    ///
    /// **Holding is the whole point.** A stub that answers instantly lets each
    /// transfer start, fail against a URL that goes nowhere, free its slot and
    /// admit the next — all within the test — so the queue drains, every part is
    /// eventually requested, and a cap that works looks identical to no cap at
    /// all. The first version of this suite did exactly that and asserted the
    /// wrong things.
    private actor TrackingServer: MediaServer {
        enum Mode {
            /// Never answers until `release()`, so slots stay held.
            case hold
            /// Throws at once, so a slot is freed and the queue moves up. This
            /// is the error path `start` recovers from.
            case failFast
            /// Answers at once with a request to a documentation address that
            /// never replies, so each part becomes a real transfer that stays
            /// in flight.
            case answer
        }

        nonisolated let descriptor: ServerDescriptor
        private(set) var requestCount = 0
        private(set) var peakConcurrent = 0
        private var outstanding = 0
        private var mode: Mode
        private var isReleased = false

        init(mode: Mode = .hold) {
            self.mode = mode
            descriptor = ServerDescriptor(
                kind: .navidrome,
                displayName: "Music",
                baseURL: URL(string: "https://music.example.test")!,
                username: "jacob"
            )
        }

        /// Lets everything held go, so a test can unwind rather than leaving
        /// tasks suspended on this actor.
        func release() { isReleased = true }

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }

        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(
                id: id,
                title: "Track \(id.remoteID)",
                timeline: .single(duration: 200, source: .remote(descriptor.baseURL))
            )
        }

        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }

        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            requestCount += 1
            outstanding += 1
            peakConcurrent = max(peakConcurrent, outstanding)
            defer { outstanding -= 1 }

            if mode == .answer {
                return URLRequest(url: URL(string: "https://192.0.2.1/rest/download.view?id=\(id.remoteID)")!)
            }
            if mode == .hold {
                while !isReleased {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            // Never returns a usable request: this suite is about how many
            // transfers are permitted to begin, never about what comes back, and
            // a real task would drag the network into it.
            throw ServerError.notAuthenticated
        }

        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func makeID(_ index: Int) -> MediaID {
        MediaID(
            serverID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            kind: .music,
            remoteID: "tr-\(index)"
        )
    }

    /// Queues `count` single-part items the way `downloadAll` does, without
    /// waiting for any of them — a held request would otherwise block the loop
    /// on its first item.
    @MainActor
    private func queueAll(
        _ count: Int,
        into downloads: DownloadManager,
        from server: TrackingServer
    ) async {
        var items: [PlaybackItem] = []
        for index in 0..<count {
            guard let item = try? await server.playbackItem(for: makeID(index)) else { continue }
            items.append(item)
        }
        for item in items {
            Task { await downloads.download(item) }
        }
        // Until every one of those has reached `download` and either taken a
        // slot or joined the queue, and every slot taken has reached the
        // server. This was a fixed 700ms, which under a full suite on a busy
        // machine was sometimes not long enough and failed "Downloads give way
        // while something is streaming" on the counts (2026-09-27, the same
        // shape as audit G10). Bounded, so a real fault still fails.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let accounted = downloads.activeTransferCount + downloads.waitingCount
            let requested = await server.requestCount
            if accounted == items.count, requested >= downloads.activeTransferCount { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeManager(
        _ label: String,
        mode: TrackingServer.Mode = .hold
    ) async -> (DownloadManager, DownloadStore, TrackingServer, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-\(label)-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.\(label).\(UUID().uuidString)"
        )
        let server = TrackingServer(mode: mode)
        await downloads.attach(servers: [.music: server])
        return (downloads, store, server, root)
    }

    // MARK: - Staying out of the player's way

    /// **The bug this pins.** Three concurrent transfers saturating slow wifi
    /// while the player streams a fourth thing is how "Playback stalled;
    /// waiting for buffer" was reached — and the cap of three was chosen "to
    /// leave a home connection room to stream at the same time", which is an
    /// estimate rather than an arbitration. §3.51 removed the worst case by
    /// making a *downloaded* track never touch the network; the ordinary case
    /// is somebody tapping Download on an album and carrying on listening.
    @Test("Downloads give way while something is streaming", .timeLimit(.minutes(1)))
    func yieldsToStreaming() async {
        let (downloads, _, server, root) = await makeManager("streaming")
        defer { try? FileManager.default.removeItem(at: root) }

        await MainActor.run { downloads.isStreaming = { true } }
        await queueAll(20, into: downloads, from: server)

        #expect(await downloads.activeTransferCount == DownloadConcurrency.whileStreaming)
        #expect(await server.peakConcurrent == DownloadConcurrency.whileStreaming)
        // Everything else is queued, not dropped — the same promise the cap
        // above makes.
        #expect(await downloads.waitingCount == 19)

        await server.release()
    }

    @Test("Playing from disk does not count as streaming", .timeLimit(.minutes(1)))
    func localPlaybackDoesNotYield() async {
        let (downloads, _, server, root) = await makeManager("local-playback")
        defer { try? FileManager.default.removeItem(at: root) }

        // What `PlaybackController.isStreaming` answers for a downloaded track:
        // it is playing, and it is not pulling bytes off a server.
        await MainActor.run { downloads.isStreaming = { false } }
        await queueAll(20, into: downloads, from: server)

        #expect(await downloads.activeTransferCount == DownloadConcurrency.whileIdle)

        await server.release()
    }

    /// Only what **starts** is bounded. A transfer already running is left
    /// alone: cancelling it to free bandwidth would throw away bytes the
    /// listener has already paid for, which is the trade this is meant to
    /// avoid rather than make.
    @Test("The rule itself")
    func theRule() {
        #expect(DownloadConcurrency.limit(isStreaming: false) == DownloadConcurrency.whileIdle)
        #expect(DownloadConcurrency.limit(isStreaming: true) == DownloadConcurrency.whileStreaming)
        #expect(DownloadConcurrency.whileStreaming >= 1, "a download that never finishes is not a fix")
        #expect(DownloadConcurrency.whileStreaming < DownloadConcurrency.whileIdle)
        // Off the screen nothing in this process can start the next part.
        #expect(DownloadConcurrency.limit(isStreaming: false, isInForeground: false) == Int.max)
        // Unless it is streaming, which keeps it running and needs the room.
        #expect(DownloadConcurrency.limit(isStreaming: true, isInForeground: false) == DownloadConcurrency.whileStreaming)
    }

    // MARK: - Leaving the screen

    /// Whether the app is on screen, as a test says it is.
    @MainActor
    private final class Screen {
        var isOn = true
        var isStreaming = false
    }

    /// **The bug this pins** (developer's device, 2026-10-10). Only three parts
    /// are given to the background session at once; the rest wait in a queue
    /// that only this process can start. With the phone locked and nothing
    /// playing, iOS suspends the process, so the next part waited for iOS to
    /// wake the app once all three had finished, and a part started from a
    /// background wake is one iOS may hold until the phone is charging. A
    /// 37-file book fetched three files and stopped.
    @Test("A queue left behind as the app leaves the screen is handed to the system", .timeLimit(.minutes(1)))
    func handsTheQueueOverOnLeaving() async {
        let (downloads, _, server, root) = await makeManager("hand-over", mode: .answer)
        defer { try? FileManager.default.removeItem(at: root) }
        let screen = await Screen()
        await MainActor.run {
            downloads.isStreaming = { screen.isStreaming }
            downloads.isInForeground = { screen.isOn }
        }

        await queueAll(12, into: downloads, from: server)
        #expect(await downloads.activeTransferCount == DownloadConcurrency.whileIdle)
        #expect(await downloads.waitingCount == 9)

        await MainActor.run { screen.isOn = false }
        await downloads.handOverQueue()

        #expect(await downloads.waitingCount == 0, "parts were left in a queue only this process can start")
        #expect(await downloads.activeTransferCount == 12)
        await downloads.removeAll()
    }

    /// Streaming keeps the process running, so the queue can wait for its
    /// slot as it does on screen; and the stream needs the connection. When
    /// it stops, the app may be suspended at any moment, so whatever is still
    /// queued goes then.
    @Test("While something streams the queue stays, and goes when the stream stops", .timeLimit(.minutes(1)))
    func keepsTheQueueWhileStreaming() async {
        let (downloads, _, server, root) = await makeManager("hand-over-streaming", mode: .answer)
        defer { try? FileManager.default.removeItem(at: root) }
        let screen = await Screen()
        await MainActor.run {
            screen.isStreaming = true
            downloads.isStreaming = { screen.isStreaming }
            downloads.isInForeground = { screen.isOn }
        }

        await queueAll(6, into: downloads, from: server)
        await MainActor.run { screen.isOn = false }
        await downloads.handOverQueue()
        #expect(await downloads.activeTransferCount == DownloadConcurrency.whileStreaming)
        #expect(await downloads.waitingCount == 5)

        // What `AppServices` does on the pause that ends the stream.
        await MainActor.run { screen.isStreaming = false }
        await downloads.fillTransferSlots()
        #expect(await downloads.waitingCount == 0)
        #expect(await downloads.activeTransferCount == 6)
        await downloads.removeAll()
    }

    // MARK: - Queuing a whole collection

    /// **`remove(_:)` was batched and `download` was not**, so every screen that
    /// downloads a collection called the single-item version once per track —
    /// each one a whole-store write, a full `reconcile()` and a directory walk,
    /// on the actor everything else needing a download queues behind.
    @Test("A collection is queued without re-resolving what is already here", .timeLimit(.minutes(1)))
    func skipsWhatIsAlreadyDownloaded() async {
        let (downloads, store, server, root) = await makeManager("collection", mode: .failFast)
        defer { try? FileManager.default.removeItem(at: root) }

        let entries = (0..<6).map { index in
            MediaEntry(id: makeID(index), role: .track, title: "Track \(index)")
        }

        // One of them is already fully on the device — **including the file**.
        // `refresh()` runs `reconcile()`, which marks a completed part pending
        // again when its file is missing, so a manifest alone is not a download.
        await installCompleted(makeID(2), title: "Track 2", in: store)
        await downloads.refresh()

        let resolved = ResolveCounter()
        await downloads.download(entries: entries) { entry in
            await resolved.record(entry.id)
            return try? await server.playbackItem(for: entry.id)
        }

        #expect(await resolved.count == 5, "the downloaded one was resolved anyway")
        #expect(await !resolved.ids.contains(makeID(2)))
    }

    /// A caller that filtered the list itself would renumber everything after
    /// the gap — and `groupIndex` is what keeps an offline track list in the
    /// order the album actually plays.
    @Test("A track's place on the record survives the skip", .timeLimit(.minutes(1)))
    func groupIndexIsThePositionOnTheRecord() async {
        let (downloads, store, server, root) = await makeManager("group-index", mode: .failFast)
        defer { try? FileManager.default.removeItem(at: root) }

        let entries = (0..<4).map { index in
            MediaEntry(id: makeID(index), role: .track, title: "Track \(index)")
        }
        await installCompleted(makeID(0), title: "Track 0", in: store)
        await downloads.refresh()

        await downloads.download(
            entries: entries,
            groupID: "album-1",
            groupTitle: "An Album",
            groupIsPlaylist: false
        ) { entry in
            try? await server.playbackItem(for: entry.id)
        }

        // Track 1 is the *second* track, not the first of what was missing.
        let second = await store.manifest(for: makeID(1))
        #expect(second?.groupIndex == 1)
        let fourth = await store.manifest(for: makeID(3))
        #expect(fourth?.groupIndex == 3)
    }

    /// Writes a manifest **and its file**, so `reconcile()` agrees the item is
    /// genuinely on the device.
    private func installCompleted(_ id: MediaID, title: String, in store: DownloadStore) async {
        try? await store.prepareDirectory(for: id)
        let file = store.directory(for: id).appending(path: "part-0.mp3")
        try? Data(repeating: 0, count: 8_192).write(to: file)
        await store.save(DownloadManifest(
            id: id,
            title: title,
            parts: [DownloadPart(
                index: 0, startOffset: 0, duration: 200,
                fileName: "part-0.mp3", state: .completed, downloadedBytes: 8_192
            )]
        ))
    }

    private actor ResolveCounter {
        private(set) var ids: [MediaID] = []
        var count: Int { ids.count }
        func record(_ id: MediaID) { ids.append(id) }
    }

    // MARK: - The cap

    @Test("Downloading a whole playlist starts three transfers, not twenty", .timeLimit(.minutes(1)))
    func capsConcurrentTransfers() async {
        let (downloads, _, server, root) = await makeManager("cap")
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(20, into: downloads, from: server)

        #expect(await server.peakConcurrent == DownloadManager.maximumConcurrentDownloads)
        #expect(await server.requestCount == DownloadManager.maximumConcurrentDownloads)
        #expect(await downloads.activeTransferCount == DownloadManager.maximumConcurrentDownloads)
        // Everything else is waiting, not lost.
        #expect(await downloads.waitingCount == 17)

        await server.release()
    }

    @Test("Everything asked for is queued, nothing is dropped", .timeLimit(.minutes(1)))
    func queuesTheRest() async {
        let (downloads, store, server, root) = await makeManager("queue")
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(10, into: downloads, from: server)

        // Every one has a manifest, and every part is pending — "Waiting" is what
        // the Downloads screen already draws for a pending part, which is exactly
        // right for one holding a place in the queue.
        for index in 0..<10 {
            let manifest = await store.manifest(for: makeID(index))
            #expect(manifest != nil, "track \(index) was dropped rather than queued")
            #expect(manifest?.parts.first?.state == .pending, "track \(index) is not waiting")
        }

        await server.release()
    }

    @Test("Waiting for a slot does not spend the part's attempt budget", .timeLimit(.minutes(1)))
    func queuedPartsDoNotBurnAttempts() async {
        let (downloads, store, server, root) = await makeManager("attempts")
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(10, into: downloads, from: server)

        // `maximumStartAttempts` is 3, and the retry pass stamps a part
        // `failed("Couldn't start after 3 attempts.")` once it is spent — an
        // error no amount of retrying clears. A part that has only ever waited in
        // a queue has attempted nothing, and being tenth in line must not look
        // like having failed three times.
        var queuedAttempts = 0
        for index in 0..<10 where await store.attemptCount(forPart: 0, of: makeID(index)) > 0 {
            queuedAttempts += 1
        }
        #expect(
            queuedAttempts == DownloadManager.maximumConcurrentDownloads,
            "only the parts actually being started should have spent an attempt"
        )

        await server.release()
    }

    // MARK: - Handing the slot on

    @Test("A freed slot goes to the next part in line", .timeLimit(.minutes(1)))
    func slotIsHandedOn() async {
        // Every request fails at once, which is the error path `start` recovers
        // from. Each failure must hand its slot on, or a queue of twenty stalls
        // for ever with three slots free — indistinguishable from downloads
        // having stopped by themselves.
        let (downloads, _, server, root) = await makeManager("handoff", mode: .failFast)
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(20, into: downloads, from: server)

        // Waits for the queue to drain rather than trusting the fixed sleep in
        // `queueAll`: twenty start-fail-hand-on cycles took longer than 700ms
        // on a loaded machine and failed one run in two (2026-09-26). A stall
        // never drains, so the deadline still catches the fault this is for.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await server.requestCount == 20, await downloads.waitingCount == 0 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }

        #expect(await server.requestCount == 20, "the queue stalled with slots free")
        #expect(await downloads.waitingCount == 0)
        // …and never exceeded the cap on the way through.
        #expect(await server.peakConcurrent <= DownloadManager.maximumConcurrentDownloads)
    }

    @Test("A cancelled item's queued parts are not started afterwards", .timeLimit(.minutes(1)))
    func cancellingDequeues() async {
        let (downloads, store, server, root) = await makeManager("dequeue")
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(8, into: downloads, from: server)

        // The last one is certainly still in the queue behind the cap.
        let victim = makeID(7)
        await downloads.cancel(victim)

        // Cancelling has to mean cancelled. Left in the queue, it would start a
        // moment later as a slot came free — the opposite of what was asked.
        #expect(await downloads.waitingCount == 4)
        let state = await store.manifest(for: victim)?.parts.first?.state
        #expect(state == .failed(reason: DownloadManager.cancelledReason))

        await server.release()
    }

    @Test("Deleting an item does not fetch it from the queue afterwards", .timeLimit(.minutes(1)))
    func removingDequeues() async {
        let (downloads, store, server, root) = await makeManager("remove")
        defer { try? FileManager.default.removeItem(at: root) }

        await queueAll(8, into: downloads, from: server)

        let victim = makeID(7)
        await downloads.remove(victim)

        // Starting a queued part after its manifest is gone would recreate the
        // download that was just deleted.
        #expect(await store.manifest(for: victim) == nil)
        #expect(await downloads.waitingCount == 4)

        await server.release()
    }
}

/// Parts the listener withdrew while they were still starting (pre-submission
/// hardening CC6, CC7).
///
/// A part spends a network round trip in `downloadRequest` before it has a
/// task, and in that window `cancel`, `remove` and signing out of the server
/// had nothing to stop: the part came back and started anyway, for a
/// download that was cancelled, deleted, or on a server that was gone.
@Suite("Withdrawn while starting")
@MainActor
struct WithdrawnWhileStartingTests {

    /// Holds every request until released, then answers with one that would
    /// really start a transfer: to a documentation address that never
    /// answers, so a task created by mistake is still there to be seen.
    private actor HeldServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob"
        )
        private(set) var requestCount = 0
        private var isReleased = false

        func release() { isReleased = true }

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            requestCount += 1
            while !isReleased { try? await Task.sleep(for: .milliseconds(10)) }
            return URLRequest(url: URL(string: "https://192.0.2.1/rest/download.view?id=\(id.remoteID)&part=\(part)")!)
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func setUp(_ label: String) -> (DownloadManager, HeldServer, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-\(label)-\(UUID().uuidString)")
        let downloads = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.\(label).\(UUID().uuidString)"
        )
        downloads.isStreaming = { false }
        let server = HeldServer()
        downloads.attach(servers: [.music: server])
        return (downloads, server, root)
    }

    private func book(on server: HeldServer, parts: Int) -> PlaybackItem {
        let id = MediaID(serverID: server.descriptor.id, kind: .music, remoteID: "album-\(UUID().uuidString.prefix(6))")
        let made = (0..<parts).map { index in
            Timeline.Part(index: index, startOffset: Double(index) * 60, duration: 60, source: .remote(server.descriptor.baseURL))
        }
        return PlaybackItem(id: id, title: "Album", timeline: Timeline(parts: made))
    }

    /// Until `count` requests have reached the server.
    private func waitForRequests(_ count: Int, on server: HeldServer) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await server.requestCount < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A download cancelled while its parts start starts none of them", .timeLimit(.minutes(1)))
    func cancelledWhileStarting() async {
        let (downloads, server, root) = setUp("cancel-starting")
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book(on: server, parts: 5)

        // An item's parts start one after another, each waiting on its
        // request, so the first is held and the other four are still to come.
        let downloading = Task { await downloads.download(item) }
        await waitForRequests(1, on: server)
        #expect(downloads.activeTransferCount == 1)

        await downloads.cancel(item.id)
        await server.release()
        _ = await downloading.value

        #expect(downloads.activeTransferCount == 0, "a cancelled part started a transfer")
        #expect(downloads.waitingCount == 0)
        let states = downloads.manifest(for: item.id)?.parts.map(\.state) ?? []
        #expect(states.allSatisfy { $0 == .failed(reason: DownloadManager.cancelledReason) }, "\(states)")
        await downloads.removeAll()
    }

    @Test("A download deleted while its request is built does not start", .timeLimit(.minutes(1)))
    func removedWhileStarting() async {
        let (downloads, server, root) = setUp("remove-starting")
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book(on: server, parts: 1)

        let downloading = Task { await downloads.download(item) }
        await waitForRequests(1, on: server)

        await downloads.remove(item.id)
        await server.release()
        _ = await downloading.value

        #expect(downloads.activeTransferCount == 0, "a deleted download started a transfer")
        #expect(downloads.manifest(for: item.id) == nil)
        await downloads.removeAll()
    }

    @Test("Signing out of a server while its part starts gives that part no transfer", .timeLimit(.minutes(1)))
    func serverForgottenWhileStarting() async {
        let (downloads, server, root) = setUp("forget-starting")
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book(on: server, parts: 1)

        let downloading = Task { await downloads.download(item) }
        await waitForRequests(1, on: server)

        await downloads.discardResumeData(forServer: server.descriptor.id)
        await server.release()
        _ = await downloading.value

        #expect(downloads.activeTransferCount == 0, "a forgotten server's part started a transfer")
        await downloads.removeAll()
    }

    @Test("A transfer that finishes for a deleted download leaves no file behind")
    func finishedForADeletedDownload() async throws {
        let (downloads, _, root) = setUp("finish-deleted")
        defer { try? FileManager.default.removeItem(at: root) }
        let temporary = URL.temporaryDirectory.appending(path: "quietcast-download-\(UUID().uuidString)")
        try Data(repeating: 7, count: 4_096).write(to: temporary)
        let gone = MediaID(serverID: UUID(), kind: .music, remoteID: "deleted")

        await downloads.finish(
            taskID: 987_654,
            taskDescription: DownloadManager.taskDescription(for: gone, part: 0),
            temporaryFile: temporary,
            fileExtension: "mp3",
            expectedBytes: 4_096
        )

        #expect(!FileManager.default.fileExists(atPath: temporary.path()), "the temporary file was left behind")
    }
}
