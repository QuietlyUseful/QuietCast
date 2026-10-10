import Foundation
import Testing
@testable import QuietCastCore

/// What happens to a download across the end of the process that started it.
///
/// **The report this pins:** audiobooks that would not download all their
/// files, and downloads that sat part-way for ever. A background `URLSession`
/// outlives the app, and iOS relaunches the app to hand over what finished
/// while it was gone. Two things went wrong at that moment:
///
/// 1. The session is recreated in `DownloadManager.init`, at launch, so its
///    delegate callbacks arrive straight away, long before `resume()` gets
///    round to `adoptRunningTasks` (it waits for every server to connect).
///    `finish` looked the task up in `inFlight`, found nothing, logged
///    "completed but was not tracked; file discarded" and **deleted the file**.
///    `fail` dropped its error the same way.
/// 2. The part had been written to disk as `.downloading` when it started, and
///    nothing ever moved it on. The watchdog restarts `.pending` parts only, so
///    a part whose task had died stayed "Downloading 40%" for good.
@Suite("Downloads across a relaunch")
struct DownloadRelaunchTests {

    /// A server that answers every download request by failing at once, and
    /// counts how often it was asked. Asked at all is what these tests need to
    /// see: whether a part was *started*, not what came back.
    private actor CountingServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!,
            username: "jacob"
        )
        private(set) var requests = 0

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Book", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            requests += 1
            throw ServerError.notAuthenticated
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func makeID() -> MediaID {
        MediaID(
            serverID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            kind: .audiobook,
            remoteID: "book-1"
        )
    }

    /// A three-file book, as the last launch left it: the first file finished,
    /// the second one mid-transfer, the third still waiting its turn.
    private func leftMidDownload(_ id: MediaID, in store: DownloadStore) async {
        await store.save(
            DownloadManifest(
                id: id,
                title: "A long book",
                parts: (0..<3).map {
                    DownloadPart(index: $0, startOffset: Double($0) * 60, duration: 60, fileName: "part-\($0).mp3")
                }
            )
        )
        _ = await store.updatePart(1, of: id, state: .downloading(fractionCompleted: 0.4))
    }

    private func makeManager(_ label: String) async -> (DownloadManager, DownloadStore, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-relaunch-\(label)-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.relaunch.\(label).\(UUID().uuidString)"
        )
        return (downloads, store, root)
    }

    // MARK: - A finished transfer delivered to a new process

    @Test("A file that finished while the app was gone is installed, not discarded")
    func installsAFileDeliveredBeforeAdoption() async throws {
        let id = makeID()
        let (downloads, store, root) = await makeManager("deliver")
        defer { try? FileManager.default.removeItem(at: root) }
        await leftMidDownload(id, in: store)

        // What `didFinishDownloadingTo` hands over: a real file, already moved
        // out of the session's temporary location, for a task this process
        // never created and has not yet adopted.
        let delivered = URL.temporaryDirectory.appending(path: "qc-delivered-\(UUID().uuidString)")
        try Data(repeating: 0xAB, count: 50_000).write(to: delivered)

        await downloads.finish(
            taskID: 7,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            temporaryFile: delivered,
            fileExtension: "mp3",
            expectedBytes: 50_000
        )

        let part = try #require(await store.manifest(for: id)?.parts.first { $0.index == 1 })
        #expect(part.state == .completed)
        #expect(part.downloadedBytes == 50_000)
        #expect(FileManager.default.fileExists(atPath: store.fileURL(for: id, part: part).path))
    }

    @Test("A transfer that failed while the app was gone keeps its resume data")
    func recordsAFailureDeliveredBeforeAdoption() async throws {
        let id = makeID()
        let (downloads, store, root) = await makeManager("fail")
        defer { try? FileManager.default.removeItem(at: root) }
        await leftMidDownload(id, in: store)

        await downloads.fail(
            taskID: 8,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            reason: "The network connection was lost.",
            resumeData: Data(repeating: 1, count: 64)
        )

        // Pending, so the retry pass continues it from the saved bytes, rather
        // than `.downloading` with nothing behind it.
        let part = try #require(await store.manifest(for: id)?.parts.first { $0.index == 1 })
        #expect(part.state == .pending)
        #expect(await store.resumeData(forPart: 1, of: id) != nil)
    }

    // MARK: - The attempt budget

    /// **A transfer that got somewhere is not a start that failed.** The budget
    /// of three is for starts that never happen: a request that cannot be built,
    /// a server that is off. A large audiobook file that drops mid-transfer on a
    /// weak connection hands back resume data, goes back to pending, and is
    /// continued; each continuation spent an attempt, so the third drop stamped
    /// it "Couldn't start after 3 attempts", an error only a manual retry
    /// clears, on a file that was most of the way there.
    @Test("A transfer that fetched something gets its attempts back")
    func resumableFailureRestoresTheBudget() async throws {
        let id = makeID()
        let (downloads, store, root) = await makeManager("budget")
        defer { try? FileManager.default.removeItem(at: root) }
        await leftMidDownload(id, in: store)
        await store.recordAttempt(forPart: 1, of: id)
        await store.recordAttempt(forPart: 1, of: id)

        await downloads.fail(
            taskID: 9,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            reason: "The network connection was lost.",
            resumeData: Data(repeating: 1, count: 64)
        )

        #expect(await store.attemptCount(forPart: 1, of: id) == 0)
    }

    @Test("A failure with nothing to resume still spends its attempt")
    func plainFailureKeepsTheBudgetSpent() async throws {
        let id = makeID()
        let (downloads, store, root) = await makeManager("budget-plain")
        defer { try? FileManager.default.removeItem(at: root) }
        await leftMidDownload(id, in: store)
        await store.recordAttempt(forPart: 1, of: id)
        await store.recordAttempt(forPart: 1, of: id)

        await downloads.fail(
            taskID: 10,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            reason: "Server returned 500.",
            resumeData: nil
        )

        #expect(await store.attemptCount(forPart: 1, of: id) == 2)
    }

    // MARK: - A part whose transfer died with the process

    @Test("A part left downloading with nothing fetching it is restarted")
    func restartsAPartOrphanedMidTransfer() {
        #expect(
            DownloadManager.retryAction(
                state: .downloading(fractionCompleted: 0.4),
                attempts: 0,
                hasLiveTask: false,
                hasServer: true
            ) == .start
        )
        // Still fetching: left alone, as before.
        #expect(
            DownloadManager.retryAction(
                state: .downloading(fractionCompleted: 0.4),
                attempts: 0,
                hasLiveTask: true,
                hasServer: true
            ) == .leave
        )
        // No server yet: waiting spends nothing, as for a pending part.
        #expect(
            DownloadManager.retryAction(
                state: .downloading(fractionCompleted: 0.4),
                attempts: 0,
                hasLiveTask: false,
                hasServer: false
            ) == .leave
        )
    }

    @Test("The retry pass picks the orphaned part up", .timeLimit(.minutes(1)))
    func retryPassReachesTheOrphanedPart() async throws {
        let id = makeID()
        let (downloads, store, root) = await makeManager("sweep")
        defer { try? FileManager.default.removeItem(at: root) }
        await leftMidDownload(id, in: store)
        // Only the orphaned part is owed: the first is done, and the third is
        // taken out of the picture so the count below means one thing.
        _ = await store.updatePart(0, of: id, state: .completed, downloadedBytes: 10)
        _ = await store.updatePart(2, of: id, state: .completed, downloadedBytes: 10)

        let server = CountingServer()
        await downloads.attach(servers: [.audiobook: server])
        await downloads.retryStalledDownloads()

        #expect(await server.requests == 1)
    }
}
