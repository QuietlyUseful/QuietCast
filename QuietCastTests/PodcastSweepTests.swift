import Foundation
import Testing
@testable import QuietCastCore

/// How the podcast sweep finds what is new.
///
/// **The fault this pins.** The sweep asked for the 25 most recently *added*
/// shows and looked inside each. A listener with more than 25 podcasts never
/// heard about a new episode of anything subscribed longer ago, however often
/// it published, and automatic download never fetched one: the show was simply
/// outside the window. Audiobookshelf's library-wide recent-episodes list is
/// ordered by publication date across every show, which is the question the
/// sweep is actually asking.
@Suite("Podcast sweep")
@MainActor
struct PodcastSweepTests {

    nonisolated private static let serverID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    nonisolated private static let lastSweep = Date(timeIntervalSince1970: 1_790_000_000)

    /// Thirty shows, added oldest first. Every show's own episodes are old
    /// except the thirtieth, the one added longest ago, which has just
    /// published.
    private actor LibraryServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            id: PodcastSweepTests.serverID,
            kind: .audiobookshelf,
            displayName: "Podcasts",
            baseURL: URL(string: "https://pods.example.test")!,
            username: "jacob"
        )

        private func episode(show: Int, number: Int, published: Date) -> MediaEntry {
            MediaEntry(
                id: MediaID(serverID: descriptor.id, kind: .podcast, remoteID: "show-\(show)", subID: "ep-\(number)"),
                role: .episode,
                title: "Episode \(number)",
                subtitle: "Show \(show)",
                publishedAt: published
            )
        }

        private var fresh: MediaEntry {
            episode(show: 30, number: 99, published: PodcastSweepTests.lastSweep.addingTimeInterval(3_600))
        }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            let old = PodcastSweepTests.lastSweep.addingTimeInterval(-86_400)
            switch request.target {
            case .recentlyAdded(kind: .podcast):
                // Newest-added first. Show 1 is the newest addition and show
                // 30 the oldest, so show 30 is last, outside a window of 25.
                // (This was `reversed()` in the first draft, which put show 30
                // first and let the test pass against the unfixed sweep.)
                let shows = (1...30).map { number in
                    MediaEntry(
                        id: MediaID(serverID: descriptor.id, kind: .podcast, remoteID: "show-\(number)"),
                        role: .podcast,
                        title: "Show \(number)"
                    )
                }
                let slice = Array(shows.prefix(request.limit))
                return BrowsePage(entries: slice, offset: 0, totalCount: shows.count, hasMore: shows.count > slice.count)
            case let .podcast(id):
                let number = Int(id.dropFirst("show-".count)) ?? 0
                let entries = number == 30 ? [fresh] : [episode(show: number, number: 1, published: old)]
                return BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false)
            case .latestEpisodes:
                // Newest published first, across every show.
                let entries = [fresh] + (1...29).map { episode(show: $0, number: 1, published: old) }
                let slice = Array(entries.dropFirst(request.offset).prefix(request.limit))
                return BrowsePage(
                    entries: slice,
                    offset: request.offset,
                    totalCount: entries.count,
                    hasMore: request.offset + slice.count < entries.count
                )
            default:
                return .empty
            }
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        /// How many episodes were resolved. On Audiobookshelf each one opens
        /// a play session, which is why a sweep that will not download must
        /// not resolve.
        private(set) var resolved = 0
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            resolved += 1
            return PlaybackItem(id: id, title: "Episode", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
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

    @Test("A new episode of a show subscribed long ago is found")
    func findsNewEpisodesOfOlderShows() async {
        let root = URL.temporaryDirectory.appending(path: "qc-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let downloads = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.sweep.\(UUID().uuidString)"
        )
        let sweeper = PodcastAutoDownloader(downloads: downloads, defaults: defaults)
        // Pretend a sweep ran before, so "new" means "since then".
        defaults.set(Self.lastSweep, forKey: "quietcast.podcasts.lastAutoDownloadSweep")

        let found = await sweeper.sweep(server: LibraryServer(), progress: [:], autoDownload: false)

        #expect(found.map(\.episode.id.remoteID) == ["show-30"])
        #expect(found.first?.showTitle == "Show 30")
    }

    // MARK: - Whether the sweep may download (QuietCast Pro)

    @MainActor
    private final class Asked {
        var sources: [DownloadRequestSource] = []
    }

    private func makeSweeper() -> (PodcastAutoDownloader, DownloadManager, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-sweep-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let downloads = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.sweep.\(UUID().uuidString)"
        )
        defaults.set(Self.lastSweep, forKey: "quietcast.podcasts.lastAutoDownloadSweep")
        return (PodcastAutoDownloader(downloads: downloads, defaults: defaults), downloads, root)
    }

    /// Without QuietCast Pro the sweep still finds and announces what is new,
    /// and must do nothing else: resolving an episode opens a play session on
    /// Audiobookshelf, and one of those per new episode would sit in the
    /// listener's history for a download that was never going to happen.
    @Test("A sweep that may not download finds the episode, resolves nothing and queues nothing")
    func refusedSweepResolvesNothing() async {
        let (sweeper, downloads, root) = makeSweeper()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = LibraryServer()
        downloads.attach(servers: [.podcast: server])
        // A free listener: their own taps are admitted, the sweep is not.
        downloads.admits = { $0 == .listener }

        let found = await sweeper.sweep(server: server, progress: [:], autoDownload: true)

        #expect(found.map(\.episode.id.remoteID) == ["show-30"])
        #expect(await server.resolved == 0)
        #expect(downloads.manifests.isEmpty)
    }

    /// The other half, and the reason `from:` may keep a default: if the
    /// sweep's call ever loses its `.automatic`, it asks as a listener, this
    /// fails, and a free listener's three downloads stop being spent by the
    /// app overnight.
    @Test("A sweep that may download asks as the sweep, never as the listener")
    func sweepAsksAsAutomatic() async {
        let (sweeper, downloads, root) = makeSweeper()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = LibraryServer()
        downloads.attach(servers: [.podcast: server])
        let asked = Asked()
        var listenerReports = 0
        downloads.admits = { source in
            asked.sources.append(source)
            return true
        }
        downloads.onListenerDownloadQueued = { listenerReports += 1 }

        _ = await sweeper.sweep(server: server, progress: [:], autoDownload: true)

        #expect(!asked.sources.isEmpty)
        #expect(asked.sources.allSatisfy { $0 == .automatic })
        #expect(listenerReports == 0)
        #expect(downloads.manifests.count == 1)
    }

    /// `HomeStore.startedThreshold` is what every other surface uses to decide
    /// an episode has been started. The sweep had its own 30, so an episode
    /// dipped into for twenty seconds showed as in progress on Home and was
    /// still announced and fetched as new.
    @Test("An episode already started counts as started by the app's one rule")
    func startedUsesTheSharedThreshold() {
        let episode = MediaEntry(
            id: MediaID(serverID: Self.serverID, kind: .podcast, remoteID: "show-1", subID: "ep-1"),
            role: .episode,
            title: "Episode 1",
            publishedAt: Self.lastSweep.addingTimeInterval(60)
        )
        let twentySeconds = LocalProgress(
            id: episode.id,
            position: 20,
            duration: 3_600,
            isFinished: false,
            updatedAt: Date()
        )
        #expect(!PodcastAutoDownloader.isNew(episode, since: Self.lastSweep, progress: twentySeconds))
    }
}
