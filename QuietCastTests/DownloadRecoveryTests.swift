import Foundation
import Testing
@testable import QuietCastCore

/// A stand-in server whose `playbackItem(for:)` answer is fixed by the test,
/// so `retry`'s title refresh can be exercised without a network.
private actor RetitlingServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let resolvedTitle: String
    private let resolvedSubtitle: String?

    init(title: String, subtitle: String? = nil) {
        descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Test",
            baseURL: URL(string: "https://media.example.test")!,
            username: "jacob"
        )
        resolvedTitle = title
        resolvedSubtitle = subtitle
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        PlaybackItem(
            id: id,
            title: resolvedTitle,
            subtitle: resolvedSubtitle,
            timeline: .single(duration: 60, source: .remote(descriptor.baseURL))
        )
    }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

private func makeID(_ remote: String = "item-1", sub: String? = nil) -> MediaID {
    MediaID(
        serverID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        kind: .podcast,
        remoteID: remote,
        subID: sub
    )
}

/// A stand-in server that answers a `.podcast(id:)` browse with a fixed episode
/// list, so the one-shot metadata repair can be exercised without a network.
/// `browseFailure` is how a launch in a tunnel is spelled.
private actor ShowBrowsingServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let episodes: [(subID: String, title: String)]
    private let showTitle: String
    private let alwaysFails: Bool
    private(set) var browseCount = 0

    init(
        showTitle: String,
        episodes: [(subID: String, title: String)],
        alwaysFails: Bool = false
    ) {
        descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Test",
            baseURL: URL(string: "https://media.example.test")!,
            username: "jacob"
        )
        self.showTitle = showTitle
        self.episodes = episodes
        self.alwaysFails = alwaysFails
    }

    func browses() -> Int { browseCount }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        browseCount += 1
        if alwaysFails { throw ServerError.notAuthenticated }
        guard case let .podcast(id) = request.target else { return .empty }
        let entries = episodes.map { episode in
            MediaEntry(
                id: MediaID(serverID: descriptor.id, kind: .podcast, remoteID: id, subID: episode.subID),
                role: .episode,
                title: episode.title,
                subtitle: showTitle,
                publishedAt: Date(timeIntervalSince1970: 1_767_225_600)
            )
        }
        return BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false)
    }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        PlaybackItem(
            id: id,
            title: "Unused",
            timeline: .single(duration: 60, source: .remote(descriptor.baseURL))
        )
    }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

/// A `UserDefaults` of its own per test, so one test's one-shot flag cannot
/// decide another's — or the developer's real device's.
private func scratchDefaults() -> UserDefaults {
    UserDefaults(suiteName: "quietcast-tests-\(UUID().uuidString)")!
}

private func makeManifest(_ id: MediaID, parts: Int = 1) -> DownloadManifest {
    DownloadManifest(
        id: id,
        title: "An episode",
        parts: (0..<parts).map {
            DownloadPart(index: $0, startOffset: 0, duration: 60, fileName: "part-\($0).mp3")
        }
    )
}

private func temporaryRoot() -> URL {
    URL.temporaryDirectory.appending(path: "quietcast-downloads-\(UUID().uuidString)")
}

@Suite("Download recovery")
struct DownloadRecoveryTests {

    // MARK: - Folder naming

    @Test("A download's folder has the same name on the next launch")
    func folderNamesAreStable() {
        // The bug this pins: the suffix was `String.hashValue`, which Swift
        // seeds per process. Every launch looked in a folder that did not
        // exist, `reconcile` marked each completed part pending, and the
        // download sat on "Waiting" while its audio was stranded in a directory
        // nothing could name any more. Pinned to a literal, because a test that
        // only compares two calls in one process would have passed then too.
        let name = DownloadStore.folderName(for: makeID())

        #expect(name == "11111111-2222-3333-4444-555555555555_podcast_item-1_0_147276976880000802")
    }

    @Test("Two items never share a folder")
    func folderNamesAreDistinct() {
        let names = Set([
            DownloadStore.folderName(for: makeID("item-1")),
            DownloadStore.folderName(for: makeID("item-2")),
            DownloadStore.folderName(for: makeID("item-1", sub: "episode-1")),
            DownloadStore.folderName(for: makeID("item-1", sub: "episode-2"))
        ])
        #expect(names.count == 4)
    }

    // MARK: - Recovering stranded audio

    @Test("Audio left under a previous launch's folder name is adopted, not re-downloaded")
    func adoptsStrandedFolder() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = makeID()
        // The store keeps its own directory inside the root it was given.
        let downloads = store.directory(for: id).deletingLastPathComponent()

        var manifest = makeManifest(id)
        manifest.parts[0].state = .completed
        manifest.parts[0].downloadedBytes = 9_000
        await store.save(manifest)

        // Exactly what the old code would have written: the same prefix, a
        // suffix from a seed this process no longer has.
        let stranded = downloads.appending(path: DownloadStore.folderPrefix(for: id) + "_9999999999999999")
        try FileManager.default.createDirectory(at: stranded, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 9_000).write(to: stranded.appending(path: "part-0.mp3"))

        await store.reconcile()

        let expected = store.directory(for: id).appending(path: "part-0.mp3")
        #expect(FileManager.default.fileExists(atPath: expected.path))
        // And because the file is where it belongs, the part stays completed
        // rather than dropping back to pending and downloading all over again.
        #expect(await store.manifest(for: id)?.parts[0].state == .completed)
    }

    @Test("Two folders that could both be the same download are left alone")
    func refusesToGuessBetweenFolders() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = makeID()
        let downloads = store.directory(for: id).deletingLastPathComponent()

        var manifest = makeManifest(id)
        manifest.parts[0].state = .completed
        await store.save(manifest)

        // Several launches, several stranded folders. Adopting one at random
        // would mean playing another episode's audio under this one's name.
        for suffix in ["111", "222"] {
            let folder = downloads.appending(path: DownloadStore.folderPrefix(for: id) + "_" + suffix)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 9_000).write(to: folder.appending(path: "part-0.mp3"))
        }

        await store.reconcile()

        let directory = store.directory(for: id)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        // Nothing was thrown away, and the part is honestly back to pending so
        // the retry pass fetches it again.
        #expect(await store.manifest(for: id)?.parts[0].state == .pending)
        #expect(FileManager.default.fileExists(
            atPath: downloads.appending(path: DownloadStore.folderPrefix(for: id) + "_111").path
        ))
    }

    @Test("A folder that says whose it is is adopted even among lookalikes")
    func adoptsByMarker() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        // Two episodes of one show: the folder name truncates before the episode
        // id, so both produce the same prefix. On a real device six folders
        // collided this way and none could be told apart.
        // Real ids, because that is what makes the name truncate: the show's
        // own id is a UUID and uses up the budget before the episode's begins.
        let show = "922839fb-68d0-4e75-ad0d-1477f61cf013"
        let mine = makeID(show, sub: "aaaaaaaa-0000-0000-0000-000000000001")
        let theirs = makeID(show, sub: "bbbbbbbb-0000-0000-0000-000000000002")
        #expect(DownloadStore.folderPrefix(for: mine) == DownloadStore.folderPrefix(for: theirs))

        let downloads = store.directory(for: mine).deletingLastPathComponent()
        var manifest = makeManifest(mine)
        manifest.parts[0].state = .completed
        await store.save(manifest)

        for (suffix, owner) in [("111", mine), ("222", theirs)] {
            let folder = downloads.appending(path: DownloadStore.folderPrefix(for: mine) + "_" + suffix)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 9_000).write(to: folder.appending(path: "part-0.mp3"))
            try Data(owner.description.utf8)
                .write(to: folder.appending(path: DownloadStore.markerFileName))
        }

        await store.reconcile()

        #expect(await store.manifest(for: mine)?.parts[0].state == .completed)
        // The other episode's folder is untouched, and is not counted as mine.
        #expect(FileManager.default.fileExists(
            atPath: downloads.appending(path: DownloadStore.folderPrefix(for: mine) + "_222").path
        ))
    }

    @Test("A lookalike folder of the right size is adopted; the wrong size is not")
    func adoptsBySize() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = makeID(
            "922839fb-68d0-4e75-ad0d-1477f61cf013",
            sub: "aaaaaaaa-0000-0000-0000-000000000001"
        )
        let downloads = store.directory(for: id).deletingLastPathComponent()

        var manifest = makeManifest(id)
        manifest.parts[0].state = .completed
        // What the server said its length was when this downloaded.
        manifest.parts[0].expectedBytes = 9_000
        await store.save(manifest)

        for (suffix, size) in [("111", 4_000), ("222", 9_000)] {
            let folder = downloads.appending(path: DownloadStore.folderPrefix(for: id) + "_" + suffix)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 7, count: size).write(to: folder.appending(path: "part-0.mp3"))
        }

        await store.reconcile()

        let adopted = store.directory(for: id).appending(path: "part-0.mp3")
        let size = try adopted.resourceValues(forKeys: [.fileSizeKey]).fileSize
        #expect(size == 9_000)
    }

    @Test("Unidentifiable audio is counted, and only removed when asked")
    func reportsAndReclaimsOrphans() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = makeID()
        let downloads = store.directory(for: id).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        for suffix in ["111", "222"] {
            let folder = downloads.appending(path: "orphan_\(suffix)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 5_000).write(to: folder.appending(path: "part-0.mp3"))
        }

        #expect(await store.orphanedBytes() == 10_000)

        // A download that is still addressable is not an orphan.
        await store.save(makeManifest(id))
        try await store.prepareDirectory(for: id)
        try Data(repeating: 1, count: 300).write(
            to: store.directory(for: id).appending(path: "part-0.mp3")
        )
        #expect(await store.orphanedBytes() == 10_000)

        #expect(await store.reclaimOrphanedFolders() == 10_000)
        #expect(await store.orphanedBytes() == 0)
        #expect(FileManager.default.fileExists(
            atPath: store.directory(for: id).appending(path: "part-0.mp3").path
        ))
    }

    // MARK: - Attempts

    @Test("A manifest written before attempts were counted still decodes")
    func decodesManifestsWithoutAttemptCount() throws {
        // A default value does not make a Codable property optional: without a
        // hand-written initialiser the missing key throws, and one throw loses
        // every manifest in the file — orphaning the audio they point at.
        let json = """
        {"index":0,"startOffset":0,"duration":60,"fileName":"part-0.mp3",
         "state":{"pending":{}},"downloadedBytes":1234}
        """
        let part = try JSONDecoder().decode(DownloadPart.self, from: Data(json.utf8))

        #expect(part.attemptCount == 0)
        #expect(part.downloadedBytes == 1234)
        #expect(part.state == .pending)
    }

    @Test("Attempts are counted, survive a reload, and reset when asked directly")
    func countsAttempts() async {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = makeID()

        let store = DownloadStore(rootDirectory: root)
        await store.save(makeManifest(id))

        #expect(await store.recordAttempt(forPart: 0, of: id) == 1)
        #expect(await store.recordAttempt(forPart: 0, of: id) == 2)

        // A count kept only in memory would let a part that fails once per
        // launch retry for ever without reaching the limit that stops it.
        let reopened = DownloadStore(rootDirectory: root)
        #expect(await reopened.attemptCount(forPart: 0, of: id) == 2)

        await reopened.resetAttempts(of: id)
        #expect(await reopened.attemptCount(forPart: 0, of: id) == 0)
    }

    // MARK: - Keep and resume data

    @Test("Keep survives a reload")
    func keepPersists() async {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = makeID()

        let store = DownloadStore(rootDirectory: root)
        await store.save(makeManifest(id))
        await store.setKept(true, for: id)

        // It protects audio from eviction, so forgetting it across a launch
        // would quietly delete the thing somebody asked to keep.
        let reopened = DownloadStore(rootDirectory: root)
        #expect(await reopened.manifest(for: id)?.isKept == true)
    }

    @Test("Resume data is kept beside the audio and consumed once")
    func resumeDataRoundTrips() async {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = makeID()
        let store = DownloadStore(rootDirectory: root)
        await store.save(makeManifest(id))

        await store.saveResumeData(Data(repeating: 3, count: 128), forPart: 0, of: id)
        #expect(await store.resumeData(forPart: 0, of: id)?.count == 128)

        // Reusing it after the task that consumed it would resume from an
        // offset the file has already moved past.
        await store.clearResumeData(forPart: 0, of: id)
        #expect(await store.resumeData(forPart: 0, of: id) == nil)
    }

    @Test("Resume data is not counted as downloaded audio")
    func resumeDataIsNotAudio() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = makeID()
        let downloads = store.directory(for: id).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        // An abandoned folder holding audio and its bookkeeping. Counting the
        // bookkeeping would put the size matching that identifies a stranded
        // folder off by exactly its length.
        let folder = downloads.appending(path: "orphan_1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 5_000).write(to: folder.appending(path: "part-0.mp3"))
        try Data(repeating: 1, count: 128).write(to: folder.appending(path: "part-0.resume"))
        try Data("whoever".utf8).write(to: folder.appending(path: DownloadStore.markerFileName))

        #expect(await store.orphanedBytes() == 5_000)
    }

    // MARK: - Retrying refreshes a mistitled manifest

    @MainActor
    @Test("Retry corrects a manifest that was mistitled before the fix that stops that")
    func retryRefreshesTitleFromAFreshlyResolvedItem() async {
        // §3.21/§3.16: an episode's manifest could be saved carrying its
        // show's own name. `download(_:)` self-corrects this on every call
        // because it always has a freshly resolved `PlaybackItem` to hand;
        // `retry(_:)` used to skip the correction entirely, since it worked
        // from the manifest alone and never asked the server for anything.
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = makeID()
        let store = DownloadStore(rootDirectory: root)

        var manifest = makeManifest(id)
        #expect(manifest.title == "An episode")
        manifest.parts[0].state = .failed(reason: "Server returned 404.")
        await store.save(manifest)

        let manager = DownloadManager(store: store)
        manager.attach(servers: [id.kind: RetitlingServer(title: "The real episode title", subtitle: "The show")])
        await manager.retry(id)

        #expect(await store.manifest(for: id)?.title == "The real episode title")
        #expect(await store.manifest(for: id)?.subtitle == "The show")
    }

    // MARK: - The retry rule

    @Test("A waiting part with nothing fetching it is restarted, three times")
    func restartsWaitingParts() {
        func action(attempts: Int) -> DownloadRetryAction {
            DownloadManager.retryAction(
                state: .pending,
                attempts: attempts,
                hasLiveTask: false,
                hasServer: true
            )
        }

        #expect(action(attempts: 0) == .start)
        #expect(action(attempts: 1) == .start)
        #expect(action(attempts: 2) == .start)
        // Three attempts have been made and it is still waiting.
        #expect(action(attempts: 3) == .giveUp)
        #expect(action(attempts: 9) == .giveUp)
    }

    @Test("A part already being fetched is never started a second time")
    func leavesLiveDownloadsAlone() {
        #expect(
            DownloadManager.retryAction(
                state: .pending,
                attempts: 0,
                hasLiveTask: true,
                hasServer: true
            ) == .leave
        )
    }

    @Test("Waiting with no server yet spends no attempts")
    func waitsForAServerRatherThanFailing() {
        // Downloads are checked as the app becomes active, which is exactly when
        // servers may not have connected. Counting those as attempts would use
        // the budget up before anything had been asked for.
        #expect(
            DownloadManager.retryAction(
                state: .pending,
                attempts: 0,
                hasLiveTask: false,
                hasServer: false
            ) == .leave
        )
    }

    @Test("Finished and failed parts are not touched")
    func ignoresPartsThatAreNotWaiting() {
        // `.downloading` used to be in this list, which pinned the fault it
        // was: a part left mid-transfer by a process that ended was never
        // restarted. See `DownloadRelaunchTests`.
        let states: [DownloadPart.State] = [
            .completed,
            // A reported failure is an answer from the server, not a start that
            // never happened; re-driving it here would loop past the limit.
            .failed(reason: "Server returned 404.")
        ]
        for state in states {
            #expect(
                DownloadManager.retryAction(
                    state: state,
                    attempts: 0,
                    hasLiveTask: false,
                    hasServer: true
                ) == .leave
            )
        }
    }

    @Test("A cancelled download is not helpfully restarted")
    func cancellationSticks() {
        // Cancelling marks parts failed rather than pending precisely so the
        // watchdog leaves them be. Pending would mean a download the listener
        // stopped — often to save a data allowance — quietly resuming two
        // minutes later, which is the opposite of what they asked for.
        #expect(
            DownloadManager.retryAction(
                state: .failed(reason: DownloadManager.cancelledReason),
                attempts: 0,
                hasLiveTask: false,
                hasServer: true
            ) == .leave
        )
    }

    // MARK: - Identifying tasks across a relaunch

    @Test("A task carries both its item and its part, whatever the remote id contains")
    func taskDescriptionsRoundTrip() {
        // After a relaunch the session still has its tasks but the app has no
        // record of them, and a completed download whose part cannot be
        // identified has its file discarded.
        for remote in ["item-1", "weird#id", "a|b", "with\\backslash", "#"] {
            let id = makeID(remote, sub: "ep#7")
            let description = DownloadManager.taskDescription(for: id, part: 3)
            let parsed = DownloadManager.parseTaskDescription(description)

            #expect(parsed?.id == id)
            #expect(parsed?.part == 3)
        }
    }

    @Test("A task from an older build is ignored rather than misread")
    func rejectsUnparsableTaskDescriptions() {
        // Tasks started before the part index was included carry a bare id.
        #expect(DownloadManager.parseTaskDescription(makeID().description) == nil)
        #expect(DownloadManager.parseTaskDescription(nil) == nil)
        #expect(DownloadManager.parseTaskDescription("") == nil)
        #expect(DownloadManager.parseTaskDescription("notanumber#x") == nil)
    }

    // MARK: - Repairing a caption that was frozen at download time

    @MainActor
    @Test("A podcast download captioned with a rendered date gets its show's name back")
    func repairsPodcastSubtitlesFrozenAtDownloadTime() async {
        // The bug: the Audiobookshelf adapter handed every episode entry
        // "2 hr ago" — formatted against the clock at the moment of the browse
        // — as its `subtitle`, and `download(_:)` copies an item's subtitle
        // onto the manifest. Days later the Downloads tab still said "2 hr
        // ago", and because `DownloadGrouping` titles a show's group from its
        // newest manifest's subtitle, so did the show's own row.
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let defaults = scratchDefaults()

        let first = makeID("show-1", sub: "ep-1")
        let second = makeID("show-1", sub: "ep-2")
        for (id, frozen) in [(first, "2 hr ago"), (second, "3 days ago")] {
            var manifest = makeManifest(id)
            manifest.subtitle = frozen
            await store.save(manifest)
        }

        let manager = DownloadManager(store: store)
        let server = ShowBrowsingServer(
            showTitle: "Field Notes",
            episodes: [(subID: "ep-1", title: "Low Tide"), (subID: "ep-2", title: "High Tide")]
        )
        manager.attach(servers: [.podcast: server])
        await manager.refresh()

        await manager.repairPodcastMetadata(defaults: defaults)

        #expect(await store.manifest(for: first)?.subtitle == "Field Notes")
        #expect(await store.manifest(for: second)?.subtitle == "Field Notes")
        #expect(await store.manifest(for: first)?.title == "Low Tide")
        #expect(await store.manifest(for: second)?.title == "High Tide")
        // The whole show in one request, not one per episode.
        #expect(await server.browses() == 1)

        // And once only: the flag is set, so the next launch spends nothing.
        await manager.repairPodcastMetadata(defaults: defaults)
        #expect(await server.browses() == 1)
    }

    @MainActor
    @Test("A device that ran the first repair still gets its episodes' dates")
    func repairFillsPublishDatesAfterTheFirstRepairRan() async {
        // The Downloads row says when an episode came out, and a manifest
        // written before that date was captured has none (forensic audit V7).
        // The repair that puts it back is the one-shot above, which has
        // already run on every device that needed the title fix, so its flag
        // is versioned: the old one being set must not stop this.
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let defaults = scratchDefaults()
        defaults.set(true, forKey: "quietcast.downloads.repairedPodcastMetadata")

        let id = makeID("show-1", sub: "ep-1")
        var manifest = makeManifest(id)
        manifest.title = "Low Tide"
        manifest.subtitle = "Field Notes"
        await store.save(manifest)
        #expect(await store.manifest(for: id)?.publishedAt == nil)

        let manager = DownloadManager(store: store)
        manager.attach(servers: [.podcast: ShowBrowsingServer(
            showTitle: "Field Notes",
            episodes: [(subID: "ep-1", title: "Low Tide")]
        )])
        await manager.refresh()

        await manager.repairPodcastMetadata(defaults: defaults)

        #expect(await store.manifest(for: id)?.publishedAt == Date(timeIntervalSince1970: 1_767_225_600))
    }

    @MainActor
    @Test("A repair that could not reach the server is not counted as done")
    func doesNotSpendTheRepairOnALaunchWithNoSignal() async {
        // A launch in a tunnel must leave the repair still owed. Marking it
        // done on a failed browse would mean the one device that needs it
        // never gets it.
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let defaults = scratchDefaults()

        let id = makeID("show-1", sub: "ep-1")
        var manifest = makeManifest(id)
        manifest.subtitle = "2 hr ago"
        await store.save(manifest)

        let manager = DownloadManager(store: store)
        let offline = ShowBrowsingServer(showTitle: "Field Notes", episodes: [], alwaysFails: true)
        manager.attach(servers: [.podcast: offline])
        await manager.refresh()

        await manager.repairPodcastMetadata(defaults: defaults)
        #expect(await store.manifest(for: id)?.subtitle == "2 hr ago")
        #expect(defaults.bool(forKey: DownloadManager.repairedPodcastMetadataKey) == false)

        // The next launch, with the server answering, finishes the job.
        let reachable = ShowBrowsingServer(
            showTitle: "Field Notes",
            episodes: [(subID: "ep-1", title: "Low Tide")]
        )
        manager.attach(servers: [.podcast: reachable])
        await manager.repairPodcastMetadata(defaults: defaults)
        #expect(await store.manifest(for: id)?.subtitle == "Field Notes")
        #expect(defaults.bool(forKey: DownloadManager.repairedPodcastMetadataKey))
    }
}
