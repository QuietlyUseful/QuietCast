import Foundation
import Testing
@testable import QuietCastCore

/// Whether a new download may start, and who is asked.
///
/// The question is asked once, in `DownloadManager`, for each of the three
/// ways a download can begin, rather than by each of the nine screens with a
/// Download button. These pin that: a refusal queues nothing, an album is one
/// download however many tracks it has, the podcast sweep asks as itself, and
/// a tap that queued nothing spends nothing.
@Suite("Starting a download asks first, once")
@MainActor
struct DownloadAdmissionTests {

    private struct Refused: Error {}

    private actor QuietServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        private(set) var resolved = 0

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            resolved += 1
            return PlaybackItem(id: id, title: "Track", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            throw ServerError.notAuthenticated
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    /// What the manager asked, and how often it reported a queued request.
    @MainActor
    private final class Gate {
        var answer = true
        var asked: [DownloadRequestSource] = []
        var queuedReports = 0
    }

    private func makeManager() -> (DownloadManager, Gate, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-admission-\(UUID().uuidString)")
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.admission.\(UUID().uuidString)"
        )
        manager.attach(servers: [.music: QuietServer()])
        let gate = Gate()
        manager.admits = { source in
            gate.asked.append(source)
            return gate.answer
        }
        manager.onListenerDownloadQueued = { gate.queuedReports += 1 }
        return (manager, gate, root)
    }

    private func track(_ n: Int) -> MediaEntry {
        MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "t\(n)"), role: .track, title: "Track \(n)")
    }

    private func album(_ name: String = "album") -> MediaEntry {
        MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: name), role: .album, title: "An album")
    }

    private func item(for entry: MediaEntry) -> PlaybackItem {
        PlaybackItem(
            id: entry.id,
            title: entry.title,
            timeline: .single(duration: 60, source: .remote(URL(string: "https://music.example.test")!))
        )
    }

    // MARK: - Refused

    @Test("A refused tap on a track queues nothing and says it needs Pro")
    func refusedTrack() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        gate.answer = false
        let entry = track(1)

        let outcome = await manager.toggle(entry, children: { [] }, resolve: item(for:))

        #expect(outcome == .needsPro)
        #expect(manager.manifest(for: entry.id) == nil)
        #expect(gate.queuedReports == 0)
    }

    /// Asked before the server is: a listener about to be shown the paywall
    /// should not wait on a round trip first, and the album's track list
    /// should not be fetched for nothing.
    @Test("A refused tap on an album never asks the server what is in it")
    func refusedAlbumDoesNotList() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        gate.answer = false
        var listed = false

        let outcome = await manager.toggle(
            album(),
            children: { listed = true; return [track(1), track(2)] },
            resolve: item(for:)
        )

        #expect(outcome == .needsPro)
        #expect(!listed)
    }

    @Test("A refused Download all queues nothing")
    func refusedCollection() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        gate.answer = false
        let tracks = [track(1), track(2), track(3)]

        let result = await manager.download(entries: tracks) { item(for: $0) }

        #expect(result.refused)
        #expect(result.outcome == .needsPro)
        #expect(tracks.allSatisfy { manager.manifest(for: $0.id) == nil })
    }

    @Test("A refused download from the player queues nothing")
    func refusedItem() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        gate.answer = false
        let entry = track(1)

        let outcome = await manager.download(item(for: entry))

        #expect(outcome == .needsPro)
        #expect(manager.manifest(for: entry.id) == nil)
    }

    // MARK: - Admitted

    /// One album is one download. Asked once and reported once, however many
    /// tracks it turned out to be and however many batches they went in.
    @Test("An album of thirty tracks is asked about once and counted once")
    func albumIsOneDownload() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        // More than one batch: `queueChunk` is twelve.
        let tracks = (1...30).map(track)

        let outcome = await manager.toggle(album(), children: { tracks }, resolve: item(for:))

        #expect(outcome == .queued(30))
        #expect(gate.asked == [.listener])
        #expect(gate.queuedReports == 1)
    }

    @Test("Download all on a collection page is asked about once and counted once")
    func collectionIsOneDownload() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let tracks = (1...30).map(track)

        let result = await manager.download(entries: tracks) { item(for: $0) }

        #expect(result.queued == 30)
        #expect(gate.asked == [.listener])
        #expect(gate.queuedReports == 1)
    }

    /// A free download is spent by a download, not by a tap that found the
    /// server down.
    @Test("A tap that queued nothing spends nothing")
    func nothingQueuedNothingSpent() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }

        let unreachable = await manager.toggle(album(), children: { throw Refused() }, resolve: item(for:))
        let unresolvable = await manager.toggle(
            album("other"),
            children: { [track(1)] },
            resolve: { _ in throw Refused() }
        )

        #expect(unreachable == .unreachable)
        #expect(unresolvable == .unreachable)
        #expect(gate.queuedReports == 0)
    }

    // MARK: - The podcast sweep

    @Test("An automatic download asks as automatic, and is not counted as the listener's")
    func automaticAsksAsItself() async {
        let (manager, gate, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = track(1)

        let outcome = await manager.download(item(for: entry), from: .automatic)

        #expect(outcome == .queued(1))
        #expect(gate.asked == [.automatic])
        #expect(gate.queuedReports == 0)
    }

    // MARK: - Wired to the real store

    /// The wiring itself, through `AppServices`: three things asked for are
    /// free, the fourth is refused, and buying Pro lets it through.
    @Test("Three free downloads, then Pro, through the app's own wiring")
    func freeAllowanceThroughAppServices() async {
        let root = URL.temporaryDirectory.appending(path: "qc-admission-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let purchases = FakePurchases()
        let pro = ProStore(
            purchases: purchases,
            defaults: UserDefaults(suiteName: "quietcast.tests.pro.\(UUID().uuidString)")!
        )
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.admission.\(UUID().uuidString)"
        )
        manager.attach(servers: [.music: QuietServer()])
        let services = AppServices(
            servers: ServerStore(
                credentials: InMemoryCredentialStore(),
                defaults: UserDefaults(suiteName: UUID().uuidString)!
            ),
            player: PlaybackController(),
            progress: ProgressCoordinator(store: ProgressStore(directory: root)),
            downloads: manager,
            listening: ListeningSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            lastPlayed: PlaybackSnapshotStore(directory: root),
            pro: pro
        )
        await pro.start()

        // An album, a single track and a second album: three things asked for.
        let first = await services.downloads.toggle(
            album("one"), children: { [track(1), track(2)] }, resolve: item(for:)
        )
        let second = await services.downloads.toggle(track(3), children: { [] }, resolve: item(for:))
        let third = await services.downloads.download(entries: [track(4), track(5)]) { item(for: $0) }
        #expect(first == .queued(2))
        #expect(second == .queued(1))
        #expect(third.queued == 2)
        #expect(pro.freeDownloadsLeft == 0)

        // The fourth.
        let refusedEntry = track(6)
        let fourth = await services.downloads.toggle(refusedEntry, children: { [] }, resolve: item(for:))
        #expect(fourth == .needsPro)
        #expect(services.downloads.manifest(for: refusedEntry.id) == nil)

        // The sweep was never allowed, with or without an allowance.
        #expect(!services.downloads.admitsAutomaticDownloads)

        await pro.purchase()
        #expect(await services.downloads.toggle(refusedEntry, children: { [] }, resolve: item(for:)) == .queued(1))
        #expect(services.downloads.admitsAutomaticDownloads)
    }
}
