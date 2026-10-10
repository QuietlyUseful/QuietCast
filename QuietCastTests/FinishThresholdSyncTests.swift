import Foundation
import Testing
@testable import QuietCastCore

/// A server that reports a finish rule, records what it was asked to push, and
/// can be made slow or unreachable.
private actor RuleServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let rules: [MediaKind: FinishRule]
    private let pushDelay: Duration?
    private var failPushes: Bool
    private(set) var pushed: [[LocalProgress]] = []

    init(
        descriptor: ServerDescriptor,
        rules: [MediaKind: FinishRule] = [:],
        pushDelay: Duration? = nil,
        failPushes: Bool = false
    ) {
        self.descriptor = descriptor
        self.rules = rules
        self.pushDelay = pushDelay
        self.failPushes = failPushes
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}

    /// How many times the coordinator asked. On Audiobookshelf each ask is a
    /// real `GET /api/libraries`, plus an item count per library where an
    /// account has more than one of a kind — `finishRules()` deliberately
    /// refuses to serve from its own cache.
    private(set) var finishRuleAsks = 0

    func finishRules() async throws -> [MediaKind: FinishRule] {
        finishRuleAsks += 1
        return rules
    }

    func pushProgress(_ progress: [LocalProgress]) async throws {
        if let pushDelay { try? await Task.sleep(for: pushDelay) }
        if failPushes { throw ServerError.network(detail: "offline") }
        pushed.append(progress)
    }

    func stopFailing() { failPushes = false }
}

private func absDescriptor() -> ServerDescriptor {
    ServerDescriptor(
        kind: .audiobookshelf,
        displayName: "ABS",
        baseURL: URL(string: "https://example.test")!,
        username: "jacob"
    )
}

private func temporaryStore() -> ProgressStore {
    ProgressStore(
        directory: URL.temporaryDirectory
            .appending(path: "quietcast-finish-\(UUID().uuidString)", directoryHint: .isDirectory)
    )
}

@Suite("Finish threshold matches the server")
struct FinishThresholdStoreTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-00000000000A")!

    private func episode() -> MediaID {
        MediaID(serverID: server, kind: .podcast, remoteID: "show-1", subID: "ep-1")
    }

    @Test("A configured threshold decides what counts as finished locally")
    func recordUsesTheConfiguredRule() async {
        // With the library set to 30s, twenty seconds from the end is finished.
        // The store used to hardcode five, so this stayed unfinished here while
        // Audiobookshelf had already retired it — the reported bug.
        let store = temporaryStore()
        await store.setFinishRules([.podcast: FinishRule(timeRemaining: 30)])

        await store.record(episode(), position: 3_580, duration: 3_600)
        #expect(await store.progress(for: episode())?.isFinished == true)
    }

    @Test("A tighter threshold than the old default is honoured too")
    func recordRespectsAShorterRule() async {
        // The failure mode in the other direction: a listener who set three
        // seconds got items marked finished five seconds early. A rule read from
        // the server has to be able to be stricter than the app's old guess, not
        // only looser.
        let store = temporaryStore()
        await store.setFinishRules([.podcast: FinishRule(timeRemaining: 3)])

        await store.record(episode(), position: 3_596, duration: 3_600)
        #expect(await store.progress(for: episode())?.isFinished == false)

        await store.record(episode(), position: 3_598, duration: 3_600)
        #expect(await store.progress(for: episode())?.isFinished == true)
    }

    @Test("A percent threshold decides too")
    func recordUsesAPercentRule() async {
        let store = temporaryStore()
        await store.setFinishRules([.podcast: FinishRule(timeRemaining: 10, percentComplete: 90)])

        await store.record(episode(), position: 3_300, duration: 3_600)
        #expect(await store.progress(for: episode())?.isFinished == true)
    }

    @Test("The rule survives a relaunch, so it still applies offline")
    func ruleIsDurable() async {
        // The moment it matters most is the one with no server: a downloaded
        // episode finished on a plane must reach the same verdict it would at
        // home.
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-finish-\(UUID().uuidString)", directoryHint: .isDirectory)

        let first = ProgressStore(directory: directory)
        await first.setFinishRules([.podcast: FinishRule(timeRemaining: 30)])

        let second = ProgressStore(directory: directory)
        #expect(await second.finishRule(for: .podcast).timeRemaining == 30)

        await second.record(episode(), position: 3_580, duration: 3_600)
        #expect(await second.progress(for: episode())?.isFinished == true)
    }

    @Test("Positions written before this build survive gaining a rule")
    func oldSnapshotsStillDecode() async {
        // Adding a field to the snapshot is only safe because it is optional and
        // the version did not move. Getting that wrong throws every position
        // away on first launch of the new build — the one failure this whole
        // file exists to prevent.
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-finish-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = """
        {"version":1,"positions":{"\(episode().description)":\
        {"position":1200,"duration":3600,"isFinished":false,"updatedAt":760000000}},\
        "pending":["\(episode().description)"]}
        """
        try? Data(legacy.utf8).write(to: directory.appending(path: "quietcast-progress.json"))

        let store = ProgressStore(directory: directory)
        #expect(await store.progress(for: episode())?.position == 1_200)
        #expect(await store.pending().count == 1)
        #expect(await store.finishRule(for: .podcast) == .audiobookshelfDefault)
    }

    @Test("Attaching a server adopts its threshold")
    @MainActor
    func coordinatorAdoptsServerRules() async {
        let store = temporaryStore()
        let coordinator = ProgressCoordinator(store: store)
        let descriptor = absDescriptor()
        let server = RuleServer(
            descriptor: descriptor,
            rules: [.podcast: FinishRule(timeRemaining: 30), .audiobook: FinishRule(timeRemaining: 45)]
        )

        await coordinator.attach(servers: [.podcast: server, .audiobook: server])

        #expect(await store.finishRule(for: .podcast).timeRemaining == 30)
        #expect(await store.finishRule(for: .audiobook).timeRemaining == 45)
    }

    /// `ServerKind.providedKinds` gives Audiobookshelf both `.audiobook` and
    /// `.podcast`, and `ServerStore.serversByKind` is keyed by kind — so the
    /// dictionary holds the *same actor* twice, and a loop over its values asks
    /// it twice. Five `GET /api/libraries` inside one launch is what that looks
    /// like in a device log.
    @Test("One server serving two kinds is asked for its rules once")
    @MainActor
    func oneServerIsAskedOnceHoweverManyKindsItServes() async {
        let store = temporaryStore()
        let coordinator = ProgressCoordinator(store: store)
        let server = RuleServer(
            descriptor: absDescriptor(),
            rules: [.podcast: FinishRule(timeRemaining: 30), .audiobook: FinishRule(timeRemaining: 45)]
        )

        await coordinator.attach(servers: [.podcast: server, .audiobook: server])

        #expect(await server.finishRuleAsks == 1)
        // And both kinds still got their own rule, which is the thing the
        // duplicate ask was accidentally paying for.
        #expect(await store.finishRule(for: .podcast).timeRemaining == 30)
        #expect(await store.finishRule(for: .audiobook).timeRemaining == 45)
    }

    /// Two genuinely different servers are two asks, not one — the dedupe keys
    /// on the library's identity (`ServerDescriptor.id`, see §3.53), so it must
    /// not collapse a Navidrome and an Audiobookshelf into one.
    @Test("Two different servers are both asked")
    @MainActor
    func differentServersAreEachAsked() async {
        let store = temporaryStore()
        let coordinator = ProgressCoordinator(store: store)
        let books = RuleServer(
            descriptor: absDescriptor(),
            rules: [.audiobook: FinishRule(timeRemaining: 45)]
        )
        let music = RuleServer(
            descriptor: ServerDescriptor(
                kind: .navidrome,
                displayName: "Navidrome",
                baseURL: URL(string: "https://example.test")!,
                username: "jacob"
            ),
            rules: [.music: FinishRule(timeRemaining: 5)]
        )

        await coordinator.attach(servers: [.audiobook: books, .music: music])

        #expect(await books.finishRuleAsks == 1)
        #expect(await music.finishRuleAsks == 1)
    }
}

@Suite("Marking played reaches the server")
struct MarkPlayedSyncTests {

    private let serverID = UUID(uuidString: "5B3F2C1A-0000-4000-8000-00000000000B")!

    private func episode() -> MediaID {
        MediaID(serverID: serverID, kind: .podcast, remoteID: "show-1", subID: "ep-1")
    }

    private func descriptorWithID() -> ServerDescriptor {
        ServerDescriptor(
            id: serverID,
            kind: .audiobookshelf,
            displayName: "ABS",
            baseURL: URL(string: "https://example.test")!,
            username: "jacob"
        )
    }

    @Test("Marking played pushes without the caller waiting on the network")
    @MainActor
    func setFinishedDoesNotBlockOnTheServer() async {
        // The HTTP client sets `waitsForConnectivity`, so an offline push does
        // not fail — it waits, up to two minutes. Awaiting the flush here put
        // every "Marked as played" toast that far behind the tap, on exactly the
        // offline device where marking a downloaded episode played is most
        // likely. Half a second stands in for the two minutes.
        let store = temporaryStore()
        let coordinator = ProgressCoordinator(store: store)
        let server = RuleServer(descriptor: descriptorWithID(), pushDelay: .milliseconds(500))
        await coordinator.attach(servers: [.podcast: server])

        let started = ContinuousClock.now
        await coordinator.setFinished(true, for: episode(), duration: 3_600)
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .milliseconds(250))
        // And the caller can still show the right thing immediately.
        #expect(coordinator.progress(for: episode())?.isFinished == true)

        // The push is genuinely on its way, not merely skipped.
        try? await Task.sleep(for: .seconds(1))
        #expect(await server.pushed.flatMap(\.self).contains { $0.id == episode() })
    }

    @Test("A pull cannot discard a mark that has not been sent yet")
    func mergeDoesNotClobberAnUnsentMark() async {
        // Marked played offline; the server's own record is later touched
        // elsewhere and so arrives with a newer timestamp. `merge` overwrites
        // the entry *and* clears its outbox flag, so the mark was lost without a
        // trace — and `startPosition`'s pull does not flush first, meaning
        // playing anything else was enough to trigger it.
        let store = temporaryStore()
        await store.record(episode(), position: 3_600, duration: 3_600, isFinished: true)
        #expect(await store.pending().count == 1)

        await store.merge(
            RemoteProgress(
                id: episode(),
                position: 600,
                duration: 3_600,
                isFinished: false,
                updatedAt: Date().addingTimeInterval(60)
            )
        )

        #expect(await store.progress(for: episode())?.isFinished == true)
        #expect(await store.progress(for: episode())?.position == 3_600)
        // Still owed, so it will reach the server rather than being dropped.
        #expect(await store.pending().count == 1)
    }

    @Test("Once pushed, the server is authoritative again")
    func mergeResumesAfterAPush() async {
        // The guard above must be temporary. If it outlived the push, another
        // device could never un-finish this item again.
        let store = temporaryStore()
        await store.record(episode(), position: 3_600, duration: 3_600, isFinished: true)
        await store.markPushed(await store.pending())

        await store.merge(
            RemoteProgress(
                id: episode(),
                position: 600,
                duration: 3_600,
                isFinished: false,
                updatedAt: Date().addingTimeInterval(60)
            )
        )
        #expect(await store.progress(for: episode())?.position == 600)
    }

    @Test("An unsent ordinary position still loses to a newer remote one")
    func mergeGuardIsNarrow() async {
        // The guard is deliberately not "pending wins". A position is a
        // byproduct of listening and the newest should win — Audiobookshelf's
        // own model — so protecting every queued entry would let a phone that
        // has been in a pocket rewind a book somebody finished listening to
        // elsewhere. Only the *decision* is protected.
        let store = temporaryStore()
        await store.record(
            episode(),
            position: 600,
            duration: 3_600,
            now: Date().addingTimeInterval(-600)
        )
        #expect(await store.pending().count == 1)

        await store.merge(
            RemoteProgress(
                id: episode(),
                position: 1_800,
                duration: 3_600,
                isFinished: false,
                updatedAt: Date()
            )
        )
        #expect(await store.progress(for: episode())?.position == 1_800)
    }

    @Test("A remote that also says finished is accepted")
    func mergeAcceptsAgreement() async {
        // The guard exists to stop a *disagreement* being resolved the wrong
        // way. When the server agrees, there is nothing to protect, and holding
        // the entry back would keep it out of step over nothing.
        let store = temporaryStore()
        await store.record(episode(), position: 3_600, duration: 3_600, isFinished: true)

        await store.merge(
            RemoteProgress(
                id: episode(),
                position: 3_590,
                duration: 3_600,
                isFinished: true,
                updatedAt: Date().addingTimeInterval(60)
            )
        )
        #expect(await store.progress(for: episode())?.isFinished == true)
        #expect(await store.progress(for: episode())?.position == 3_590)
    }

    @Test("A failed push is retried rather than waiting for the next launch")
    @MainActor
    func failedPushIsRetried() async {
        // Marking an episode played and putting the phone down reaches no other
        // route into `flush`, so a failure had nothing scheduled behind it.
        #expect(ProgressCoordinator.nextBackoff(after: nil) == ProgressCoordinator.firstRetryDelay)
        #expect(ProgressCoordinator.nextBackoff(after: 30) == 60)
        // Capped: no signal can last hours, and should not cost a request a
        // minute for all of them.
        #expect(ProgressCoordinator.nextBackoff(after: 300) == ProgressCoordinator.maxRetryDelay)
        #expect(ProgressCoordinator.nextBackoff(after: 600) == ProgressCoordinator.maxRetryDelay)
    }

    @Test("A push that fails leaves the mark queued")
    @MainActor
    func failedPushStaysQueued() async {
        let store = temporaryStore()
        let coordinator = ProgressCoordinator(store: store)
        let server = RuleServer(descriptor: descriptorWithID(), failPushes: true)
        await coordinator.attach(servers: [.podcast: server])

        await coordinator.setFinished(true, for: episode(), duration: 3_600)
        await coordinator.flush()

        #expect(await store.pending().count == 1)
        #expect(await store.progress(for: episode())?.isFinished == true)

        // And it goes out as soon as anything reaches the server again.
        await server.stopFailing()
        await coordinator.flush()
        #expect(await store.pending().isEmpty)
        #expect(await server.pushed.flatMap(\.self).contains { $0.id == episode() })
    }
}
