import Foundation
import Synchronization
import Testing
@testable import QuietCastCore

/// The transfer engine port (docs/android/shared-code.md §3): `DownloadManager`
/// over an engine this test controls, so the rules it keeps about a background
/// transfer hold on both platforms, whichever engine fetches the bytes.
///
/// The suites that run real background sessions (`DownloadRelaunchTests`,
/// `PinnedDownloadTrustTests` and others) stay: they prove the Apple engine.
@Suite("The transfer engine port", .serialized)
@MainActor
struct TransferEnginePortTests {

    // MARK: - Doubles

    final class FakeTask: TransferTask, @unchecked Sendable {
        let transferID: Int
        let label: String?
        let request: URLRequest?
        let resumedFrom: Data?
        var began = false
        var cancelled = false
        /// Finished or failed: a real task is `.completed` from then on.
        var ended = false
        var resumeDataOnCancel: Data?
        weak var engine: FakeEngine?

        init(id: Int, label: String, request: URLRequest?, resumedFrom: Data?) {
            transferID = id
            self.label = label
            self.request = request
            self.resumedFrom = resumedFrom
        }

        var isLive: Bool { began && !cancelled && !ended }
        func begin() {
            began = true
            engine?.onBegin?(self)
        }
        func cancel() { cancelled = true }
        func cancelKeepingResumeData() async -> Data? {
            cancelled = true
            return resumeDataOnCancel
        }
    }

    final class FakeEngine: TransferEngine, @unchecked Sendable {
        weak var delegate: (any TransferEngineDelegate)?
        private(set) var tasks: [FakeTask] = []
        private var nextID = 1
        /// Runs inside `begin()`, as an engine's own queue might deliver an
        /// event before the manager's next line.
        var onBegin: ((FakeTask) -> Void)?

        var allowsCellularAccess: Bool { true }

        func prepare(_ request: URLRequest, label: String) -> any TransferTask {
            make(label: label, request: request, resumedFrom: nil)
        }
        func prepare(resumingFrom resumeData: Data, label: String) -> any TransferTask {
            make(label: label, request: nil, resumedFrom: resumeData)
        }
        func transfers() async -> [any TransferTask] { tasks }

        /// A transfer left by an earlier launch, which this manager never made.
        func adoptLeftover(label: String) -> FakeTask {
            let task = make(label: label, request: nil, resumedFrom: nil)
            task.began = true
            return task
        }

        private func make(label: String, request: URLRequest?, resumedFrom: Data?) -> FakeTask {
            let task = FakeTask(id: nextID, label: label, request: request, resumedFrom: resumedFrom)
            task.engine = self
            nextID += 1
            tasks.append(task)
            return task
        }

        /// The transfer ended with a body, written to a temporary file that is
        /// gone once this returns, as a real engine's is.
        func finish(_ task: FakeTask, status: Int, body: Data, headers: [String: String] = [:]) throws {
            task.ended = true
            let file = URL.temporaryDirectory.appending(path: "qc-transfer-\(UUID().uuidString)")
            try body.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            delegate?.transferFinished(
                task.transferID,
                label: task.label,
                file: file,
                response: TransferResponse(
                    status: status,
                    suggestedFilename: "part.mp3",
                    mimeType: "audio/mpeg",
                    url: task.request?.url,
                    expectedContentLength: headers["Content-Length"].flatMap(Int64.init) ?? -1,
                    contentRange: headers["Content-Range"]
                )
            )
        }

        func fail(_ task: FakeTask, reason: String?, resumeData: Data? = nil) {
            task.ended = true
            delegate?.transferFailed(task.transferID, label: task.label, reason: reason, resumeData: resumeData)
        }
    }

    private actor StubServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!,
            username: "jacob"
        )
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
            URLRequest(url: descriptor.baseURL.appending(path: "api/items/\(id.remoteID)/file/\(part)"))
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    // MARK: - Fixtures

    private let server = StubServer()

    private func make() -> (DownloadManager, FakeEngine, DownloadStore, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-transfer-port-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let engine = FakeEngine()
        let downloads = DownloadManager(store: store, makeEngine: { _, _, delegate in
            engine.delegate = delegate
            return engine
        })
        downloads.attach(servers: [.audiobook: server])
        return (downloads, engine, store, root)
    }

    private func book(parts: Int = 1) -> PlaybackItem {
        let id = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-\(UUID().uuidString.prefix(8))")
        let base = server.descriptor.baseURL
        return PlaybackItem(
            id: id,
            title: "A long book",
            timeline: Timeline(sequentialDurations: (0..<parts).map { (60, .remote(base.appending(path: "p\($0).mp3"))) })
        )
    }

    /// Audio, by its opening bytes, and more than the smallest body taken as
    /// an error page.
    private func audio(_ bytes: Int = 8_192) -> Data {
        Data([0x49, 0x44, 0x33, 0x04] + [UInt8](repeating: 0xAB, count: bytes - 4))
    }

    private func waitFor(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<300 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func part(_ index: Int, of id: MediaID, in downloads: DownloadManager) -> DownloadPart? {
        downloads.manifest(for: id)?.parts.first { $0.index == index }
    }

    // MARK: - Starting

    @Test("A part is handed over labelled with what it is, and only then begun")
    func startsLabelled() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()

        await downloads.download(item)
        #expect(await waitFor { engine.tasks.contains(where: \.began) })

        let task = try #require(engine.tasks.first)
        #expect(task.label == DownloadManager.taskDescription(for: item.id, part: 0))
        #expect(task.request?.url?.path() == "/api/items/\(item.id.remoteID)/file/0")
        #expect(task.request?.allowsCellularAccess == false, "the listener's choice travels on the request")
    }

    /// An engine may deliver a finished file before the line after `begin()`
    /// runs. The manager has to know the transfer by then.
    @Test("A transfer that finishes the moment it begins is installed")
    func finishesInsideBegin() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let body = audio()
        engine.onBegin = { task in try? engine.finish(task, status: 200, body: body, headers: ["Content-Length": "\(body.count)"]) }
        let item = book()

        await downloads.download(item)

        #expect(await waitFor { part(0, of: item.id, in: downloads)?.state.isCompleted == true })
    }

    // MARK: - Finishing

    /// A transfer "finishes" for any response that ended, an error page
    /// included: saving that produced 28-byte "audio files" marked downloaded.
    @Test("A refusal from the server is not installed as audio")
    func refusalIsNotInstalled() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { !engine.tasks.isEmpty })

        try engine.finish(engine.tasks[0], status: 401, body: Data("Unauthorized".utf8))
        // Asked for once more, signed again (§3.100): the first may only have
        // waited past its token's hour.
        #expect(await waitFor { engine.tasks.count == 2 && engine.tasks[1].began })
        try engine.finish(engine.tasks[1], status: 401, body: Data("Unauthorized".utf8))

        #expect(await waitFor {
            if case let .failed(reason) = part(0, of: item.id, in: downloads)?.state {
                return reason == CoreStrings.text("Sign-in expired.")
            }
            return false
        })
    }

    /// state-of-the-app §3.50: a file that arrives short keeps its header and
    /// declares its full length, so it opens and plays and runs out.
    @Test("A file shorter than the server said is not installed")
    func shortFileIsRefused() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { !engine.tasks.isEmpty })

        try engine.finish(engine.tasks[0], status: 200, body: audio(8_192), headers: ["Content-Length": "100000"])

        #expect(await waitFor {
            if case .failed = part(0, of: item.id, in: downloads)?.state { return true }
            return false
        })
    }

    /// A 206 is a resumed transfer: its `Content-Length` is the remainder, and
    /// the whole file's length is after the slash in `Content-Range`.
    @Test("A resumed transfer is checked against the whole file's length")
    func resumedTransferIsChecked() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { !engine.tasks.isEmpty })
        let body = audio(8_192)

        try engine.finish(
            engine.tasks[0], status: 206, body: body,
            headers: ["Content-Length": "4096", "Content-Range": "bytes 4096-8191/\(body.count)"]
        )

        #expect(await waitFor { part(0, of: item.id, in: downloads)?.state.isCompleted == true })
    }

    /// The case the whole-length check is for: a resumed file, assembled from
    /// two pieces, ending short of the whole. Checked against the remainder
    /// it would always look big enough.
    @Test("A resumed transfer that ends short of the whole file is refused")
    func resumedShortIsRefused() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { !engine.tasks.isEmpty })

        try engine.finish(
            engine.tasks[0], status: 206, body: audio(8_192),
            headers: ["Content-Length": "4096", "Content-Range": "bytes 6000-10095/10096"]
        )

        #expect(await waitFor {
            if case .failed = part(0, of: item.id, in: downloads)?.state { return true }
            return false
        })
    }

    // MARK: - Failing, cancelling, resuming

    @Test("What a broken transfer fetched is kept, and the next attempt carries on from it")
    func resumeDataIsKeptAndUsed() async throws {
        let (downloads, engine, store, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { !engine.tasks.isEmpty })
        let saved = Data("resume-from-here".utf8)

        engine.fail(engine.tasks[0], reason: "The network connection was lost.", resumeData: saved)
        #expect(await waitFor { await store.resumeData(forPart: 0, of: item.id) == saved })

        await downloads.retry(item.id)
        #expect(await waitFor { engine.tasks.contains { $0.resumedFrom == saved && $0.began } })
        #expect(await store.resumeData(forPart: 0, of: item.id) == nil, "consumed, so a stale offset is never used twice")
    }

    @Test("Cancelling keeps what was fetched")
    func cancelKeepsResumeData() async throws {
        let (downloads, engine, store, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { engine.tasks.first?.began == true })
        engine.tasks[0].resumeDataOnCancel = Data("half".utf8)

        await downloads.cancel(item.id)

        #expect(engine.tasks[0].cancelled)
        #expect(await store.resumeData(forPart: 0, of: item.id) == Data("half".utf8))
    }

    @Test("A file that arrives after its download was removed is thrown away")
    func lateFileAfterRemovalIsDiscarded() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { engine.tasks.first?.began == true })
        let task = engine.tasks[0]

        await downloads.remove(item.id)
        #expect(task.cancelled)
        try engine.finish(task, status: 200, body: audio())

        try? await Task.sleep(for: .milliseconds(100))
        #expect(downloads.manifest(for: item.id) == nil)
    }

    /// Removed, then downloaded again: the old transfer's label names the new
    /// download's part, so only the record of what removal stopped keeps its
    /// late file out of it.
    @Test("A removed transfer's late file does not land in the same item downloaded again")
    func lateFileAfterRedownloadIsDiscarded() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book()
        await downloads.download(item)
        #expect(await waitFor { engine.tasks.first?.began == true })
        let old = engine.tasks[0]

        await downloads.remove(item.id)
        await downloads.download(item)
        #expect(await waitFor { engine.tasks.count == 2 && engine.tasks[1].began })

        try engine.finish(old, status: 200, body: audio())
        try? await Task.sleep(for: .milliseconds(200))

        #expect(part(0, of: item.id, in: downloads)?.state.isCompleted == false, "the new transfer has not finished")
    }

    // MARK: - Across a relaunch

    /// A background transfer outlives the process. The label is the only way a
    /// new process can say which part a finished file belongs to.
    @Test("A file from a transfer this launch never made is installed by its label")
    func leftoverIsInstalledByLabel() async throws {
        let (downloads, engine, _, root) = make()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = book(parts: 2)
        await downloads.download(item)
        #expect(await waitFor { engine.tasks.count >= 1 })

        // As though an earlier launch had started part 1 and been killed.
        let leftover = engine.adoptLeftover(label: DownloadManager.taskDescription(for: item.id, part: 1))
        try engine.finish(leftover, status: 200, body: audio())

        #expect(await waitFor { part(1, of: item.id, in: downloads)?.state.isCompleted == true })
    }
}
