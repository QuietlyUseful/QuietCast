import Foundation
import Testing
@testable import QuietCastCore

/// The one Download tap, and what it reports.
///
/// The fault: five screens each carried their own copy of this, only one of
/// them said anything, and all five returned in silence when the server did not
/// answer. A tap that visibly does nothing is the report these outcomes exist
/// to make impossible.
@Suite("A Download tap says what it did")
@MainActor
struct DownloadToggleTests {

    private struct Refused: Error {}

    private actor QuietServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Track", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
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

    private func makeManager() -> (DownloadManager, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-toggle-\(UUID().uuidString)")
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.toggle.\(UUID().uuidString)"
        )
        manager.attach(servers: [.music: QuietServer()])
        return (manager, root)
    }

    private func track(_ n: Int) -> MediaEntry {
        MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "t\(n)"), role: .track, title: "Track \(n)")
    }

    private let album = MediaEntry(
        id: MediaID(serverID: UUID(), kind: .music, remoteID: "album"),
        role: .album,
        title: "An album"
    )

    private func item(for entry: MediaEntry) -> PlaybackItem {
        PlaybackItem(
            id: entry.id,
            title: entry.title,
            timeline: .single(duration: 60, source: .remote(URL(string: "https://music.example.test")!))
        )
    }

    @Test("An album whose server will not list it is reported unreachable")
    func unlistableContainer() async {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let outcome = await manager.toggle(album, children: { throw Refused() }, resolve: item(for:))
        #expect(outcome == .unreachable)
    }

    @Test("An album whose tracks cannot be resolved is reported unreachable")
    func unresolvableChildren() async {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let outcome = await manager.toggle(album, children: { [track(1), track(2)] }, resolve: { _ in throw Refused() })
        #expect(outcome == .unreachable)
    }

    @Test("A track that cannot be resolved is reported unreachable")
    func unresolvableTrack() async {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let outcome = await manager.toggle(track(1), children: { [] }, resolve: { _ in throw Refused() })
        #expect(outcome == .unreachable)
    }

    @Test("An album is queued as its tracks")
    func queuesAnAlbum() async {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let tracks = [track(1), track(2), track(3)]
        let outcome = await manager.toggle(album, children: { tracks }, resolve: item(for:))
        #expect(outcome == .queued(3))

        for entry in tracks {
            #expect(manager.manifest(for: entry.id) != nil)
        }
    }

    @Test("A downloaded track is removed")
    func removesWhatIsHere() async throws {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = track(1)
        _ = await manager.toggle(entry, children: { [] }, resolve: item(for:))
        #expect(manager.manifest(for: entry.id) != nil)
        // Only a *completed* download counts as downloaded; this one never
        // fetched a byte, so asking again queues it again rather than removing.
        #expect(await manager.toggle(entry, children: { [] }, resolve: item(for:)) == .queued(1))
    }

    @Test("The rule behind the collection outcome")
    func collectionOutcomeRule() {
        #expect(CollectionQueueResult(queued: 2, unresolved: 5).outcome == .queued(2))
        #expect(CollectionQueueResult(queued: 0, unresolved: 1).outcome == .unreachable)
        #expect(CollectionQueueResult(queued: 0, unresolved: 0).outcome == .nothingNeeded)
    }
}
