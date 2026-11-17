import Foundation
import Testing
@testable import QuietCastCore

/// A manifest read, held across a server round trip, then written back whole
/// (pre-submission hardening CC8).
///
/// Every field was written as it was at the read, so whatever the store
/// learned in the window was taken back: a part that finished went back to
/// pending and was fetched again, and a Keep set meanwhile was undone. Each
/// test holds the server's answer, changes the store while it is held, then
/// lets it go and looks at what survived.
@Suite("Stale manifest writes")
@MainActor
struct StaleManifestWriteTests {

    /// Holds `playbackItem`, a show's browse and a cover lookup until released.
    /// Download requests go to a documentation address that never answers, so
    /// a part started by mistake stays visible as a transfer.
    private actor HeldServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        private(set) var heldCount = 0
        private var isReleased = false

        func release() { isReleased = true }

        private func hold() async {
            heldCount += 1
            while !isReleased { try? await Task.sleep(for: .milliseconds(10)) }
        }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            await hold()
            guard case let .podcast(showID) = request.target else { return .empty }
            let entry = MediaEntry(
                id: MediaID(serverID: descriptor.id, kind: .podcast, remoteID: showID, subID: "ep-1"),
                role: .episode,
                title: "Low Tide",
                subtitle: "Field Notes"
            )
            return BrowsePage(entries: [entry], offset: 0, totalCount: 1, hasMore: false)
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            await hold()
            return PlaybackItem(
                id: id, title: "The real title",
                timeline: .single(duration: 60, source: .remote(descriptor.baseURL))
            )
        }
        /// The book's files as the manifests here have them: two, a minute
        /// each. Retry compares, and starts a changed book again (§3.91).
        func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem {
            PlaybackItem(
                id: entry.id, title: "The real title",
                timeline: Timeline(sequentialDurations: [
                    (60, .remote(descriptor.baseURL)), (60, .remote(descriptor.baseURL))
                ])
            )
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: URL(string: "https://192.0.2.1/api/items/\(id.remoteID)/file/\(part)")!)
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL {
            await hold()
            return descriptor.baseURL.appending(path: "cover")
        }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func setUp(_ label: String, kind: MediaKind) -> (DownloadManager, DownloadStore, HeldServer, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-\(label)-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let downloads = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.\(label).\(UUID().uuidString)")
        downloads.isStreaming = { false }
        let server = HeldServer()
        downloads.attach(servers: [kind: server])
        return (downloads, store, server, root)
    }

    private func manifest(_ id: MediaID, parts: Int, state: DownloadPart.State) -> DownloadManifest {
        var made = DownloadManifest(
            id: id, title: "An old title",
            parts: (0..<parts).map {
                DownloadPart(index: $0, startOffset: Double($0) * 60, duration: 60, fileName: "part-\($0).mp3")
            }
        )
        for index in made.parts.indices { made.parts[index].state = state }
        return made
    }

    /// What a transfer finishing does: the file in place, then the part
    /// marked. Without the file `reconcile` rightly calls it unfinished.
    private func finishFirstPart(of id: MediaID, in store: DownloadStore) async {
        await finishPart(0, of: id, in: store)
    }

    private func finishPart(_ index: Int, of id: MediaID, in store: DownloadStore) async {
        try? await store.prepareDirectory(for: id)
        guard let part = await store.manifest(for: id)?.parts.first(where: { $0.index == index }) else { return }
        try? Data(repeating: 1, count: 4_096).write(to: store.fileURL(for: id, part: part))
        await store.updatePart(index, of: id, state: .completed, downloadedBytes: 4_096)
    }

    /// Holds the request for part 0 until released, and notes every part
    /// asked for.
    private actor HeldRequestServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        private(set) var requestedParts: [Int] = []
        private var isReleased = false

        func release() { isReleased = true }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "A book", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            requestedParts.append(part)
            if part == 0 {
                while !isReleased { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return URLRequest(url: URL(string: "https://192.0.2.1/api/items/\(id.remoteID)/file/\(part)")!)
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    /// The developer's log of 2026-10-10: `Installed part 36`, then at once
    /// `Restarting 1 stalled part(s) of 37, from part 36`, and the same 42 MB
    /// fetched and installed a second time. The check read every manifest
    /// once, then awaited part by part; a part that finished in between was
    /// still `.downloading` in its copy, and its task had already left both
    /// the session's list and the manager's.
    @Test("A part that finishes while the stall check runs is not fetched again", .timeLimit(.minutes(1)))
    func stallCheckKeepsWhatFinishedMeanwhile() async {
        let root = URL.temporaryDirectory.appending(path: "qc-stale-stall-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let downloads = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.stale-stall.\(UUID().uuidString)")
        downloads.isStreaming = { false }
        let server = HeldRequestServer()
        downloads.attach(servers: [.audiobook: server])
        let id = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-4")
        // What a process that ended mid-transfer leaves: both parts claiming
        // to download, with nothing in this process fetching either.
        await store.save(manifest(id, parts: 2, state: .downloading(fractionCompleted: 0.5)))

        let checking = Task { await downloads.retryStalledDownloads() }
        let deadline = ContinuousClock.now + .seconds(10)
        while await server.requestedParts.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        // While part 0's request is being built, part 1's transfer lands.
        await finishPart(1, of: id, in: store)
        await server.release()
        await checking.value

        #expect(await server.requestedParts == [0], "the part that had just finished was fetched again")
        #expect(await store.manifest(for: id)?.parts.first { $0.index == 1 }?.state == .completed)
        await downloads.removeAll()
    }

    private func waitUntilHeld(_ server: HeldServer) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await server.heldCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A part that finishes while Retry asks the server stays finished", .timeLimit(.minutes(1)))
    func retryKeepsWhatFinishedMeanwhile() async {
        let (downloads, store, server, root) = setUp("stale-retry", kind: .audiobook)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1")
        await store.save(manifest(id, parts: 2, state: .failed(reason: "Server returned 503.")))

        let retrying = Task { await downloads.retry(id) }
        await waitUntilHeld(server)

        // While the title is being asked for: the first file arrives (its
        // transfer outlived the failure the row was showing), and the
        // listener sets Keep.
        await finishFirstPart(of: id, in: store)
        await store.setKept(true, for: id)

        await server.release()
        await retrying.value

        let stored = await store.manifest(for: id)
        #expect(stored?.parts.first { $0.index == 0 }?.state == .completed, "the finished part was put back to fetch again")
        #expect(stored?.isKept == true, "Keep was undone")
        #expect(stored?.title == "The real title")
        await downloads.removeAll()
    }

    @Test("The podcast repair does not take back a part that finished during its browse", .timeLimit(.minutes(1)))
    func podcastRepairKeepsWhatFinishedMeanwhile() async {
        let (downloads, store, server, root) = setUp("stale-repair", kind: .podcast)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = TestDefaults.named("quietcast-tests-\(UUID().uuidString)")
        let id = MediaID(serverID: server.descriptor.id, kind: .podcast, remoteID: "show-1", subID: "ep-1")
        var episode = manifest(id, parts: 1, state: .downloading(fractionCompleted: 0.5))
        episode.subtitle = "2 hr ago"
        await store.save(episode)
        await downloads.refresh()

        let repairing = Task { await downloads.repairPodcastMetadata(defaults: defaults) }
        await waitUntilHeld(server)
        await finishFirstPart(of: id, in: store)
        await store.setKept(true, for: id)
        await server.release()
        await repairing.value

        let stored = await store.manifest(for: id)
        #expect(stored?.parts.first?.state == .completed, "the repair wrote back the part as it was before the browse")
        #expect(stored?.isKept == true, "Keep was undone")
        #expect(stored?.subtitle == "Field Notes")
        await downloads.removeAll()
    }

    @Test("Asking again for a download does not take back a part that finished while it was prepared", .timeLimit(.minutes(1)))
    func redownloadKeepsWhatFinishedMeanwhile() async {
        let (downloads, store, server, root) = setUp("stale-queue", kind: .audiobook)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-2")
        // On disk with no cover, so preparing it asks the server for one.
        await store.save(manifest(id, parts: 2, state: .failed(reason: "Server returned 503.")))

        let item = PlaybackItem(
            id: id, title: "The real title",
            artwork: .remote(id),
            timeline: Timeline(parts: (0..<2).map {
                Timeline.Part(index: $0, startOffset: Double($0) * 60, duration: 60, source: .remote(server.descriptor.baseURL))
            })
        )
        let downloading = Task { await downloads.download(item) }
        await waitUntilHeld(server)
        await finishFirstPart(of: id, in: store)
        await store.setKept(true, for: id)
        await server.release()
        _ = await downloading.value

        let stored = await store.manifest(for: id)
        #expect(stored?.parts.first { $0.index == 0 }?.state == .completed, "the finished part was queued to fetch again")
        #expect(stored?.isKept == true, "Keep was undone")
        #expect(stored?.parts.first { $0.index == 1 }?.state.isCompleted == false)
        await downloads.removeAll()
    }

    @Test("A field change applies to the manifest as stored, and writes nothing when nothing changed")
    func updateAppliesToTheStoredManifest() async {
        let root = URL.temporaryDirectory.appending(path: "qc-stale-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-3")
        await store.save(manifest(id, parts: 1, state: .pending))
        await store.updatePart(0, of: id, state: .completed)

        let changed = await store.update(id) { $0.chapters = [Chapter(id: 0, title: "One", start: 0, end: 60)]; return true }
        let unchanged = await store.update(id) { _ in false }

        let reloaded = await DownloadStore(rootDirectory: root).manifest(for: id)
        #expect(reloaded?.parts.first?.state == .completed)
        #expect(reloaded?.chapters.count == 1)
        #expect(changed)
        #expect(!unchanged)
        #expect(await store.update(MediaID(serverID: UUID(), kind: .audiobook, remoteID: "none")) { _ in true } == false)
    }
}
