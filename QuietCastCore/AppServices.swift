import Foundation
import Synchronization
import Observation

/// The stores, and the wiring between them, owned in one place.
///
/// This exists because **CarPlay is a second scene**. The stores used to be
/// `@State` on the SwiftUI `App`, which meant they came into existence when the
/// phone's window did — and a CarPlay scene can connect before that window
/// exists, or instead of it entirely when the phone is locked in a cradle. A
/// CarPlay scene reaching for its own `ServerStore` would have authenticated a
/// second time, kept its own positions, and shown a library that disagreed with
/// the one in your hand.
///
/// Same lesson as `DownloadManager.shared`, one level up: anything two scenes
/// both need cannot belong to either.
@MainActor
@Observable
public final class AppServices {

    #if canImport(StoreKit)
    /// The phone's. Android's composition root is the bridge's `AppModel`,
    /// which makes its own over Play Billing.
    public static let shared: AppServices = {
        #if DEBUG
        // The App Store's pictures: the real app over a library made for the
        // purpose. See `Showcase`.
        if Showcase.isRequested { return Showcase.makeServices(purchases: purchaseProvider()) }
        #endif
        return AppServices(pro: ProStore(purchases: purchaseProvider()))
    }()

    /// The App Store, or in a debug build a stand-in chosen with
    /// `-quietcastPro owned` or `-quietcastPro free`, which is how the UI
    /// tests photograph both sides of the paywall without a sandbox account.
    private static func purchaseProvider() -> any PurchaseProviding {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-quietcastPro"), arguments.indices.contains(index + 1) {
            return PreviewPurchases(owned: arguments[index + 1] == "owned")
        }
        #endif
        return StoreKitPurchases()
    }
    #endif

    public let servers: ServerStore
    #if canImport(Network)
    private var networkWatch: NetworkWatch?
    #endif
    public let player: PlaybackController
    public let progress: ProgressCoordinator
    public let downloads: DownloadManager
    public let listening: ListeningSettings
    /// What was playing last, so the car can pick it up. Music has no
    /// server-side position, so without this "carry on with the album" would be
    /// unanswerable — see `PlaybackSnapshot`.
    public let lastPlayed: PlaybackSnapshotStore
    /// Whether the app has earned the right to ask for an App Store review.
    ///
    /// Here rather than in a view because it is a rule with state behind it,
    /// and because CarPlay drives playback too — the day count has to be the
    /// same number whichever scene did the listening.
    public let review: ReviewPrompt
    /// Who has bought QuietCast Pro, and what a free listener has left.
    ///
    /// Here rather than on a screen for the reason everything else is: the
    /// car asks it which tabs to draw, the podcast sweep asks it whether it
    /// may download, and neither has a window.
    public let pro: ProStore
    /// Keeps what is next on the device (§3.104).
    @ObservationIgnored private lazy var nextListen = NextListen(downloads: downloads)
    /// Music Assistant's speakers, for carrying on in another room (§3.101).
    public let speakers: SpeakerStore
    #if canImport(WatchConnectivity)
    /// Mirrors playback to a paired Watch and applies the commands it sends
    /// back. Absent from the type on macOS, where `WatchConnectivity` does
    /// not exist — the same guard `PhoneWatchConnectivityCoordinator` itself
    /// uses, so this property simply is not part of the type there rather
    /// than being unavailable at runtime.
    public let watchConnectivity: PhoneWatchConnectivityCoordinator
    #endif

    /// Whether `bootstrap()` has finished, including the first attempt at
    /// connecting saved servers.
    ///
    /// Observed on purpose — the splash screen's body derives from it, and
    /// `@ObservationIgnored` on something a body reads is the trap this project
    /// has already been caught by once. It says *finished*, not *succeeded*: a
    /// server that refused is still a launch that is over, and the app behind
    /// has its own way of saying so.
    public private(set) var hasBootstrapped = false

    // MARK: - Knowing what is playing

    /// Everything that wants to hear "what is playing changed", as a **list**.
    ///
    /// `PlaybackController.onActiveItemChanged` is a single slot, and
    /// `performPrepare` claims it — so the next thing that needed the same
    /// signal had no way to get it. That is not hypothetical, and it has cost
    /// twice already: `PhoneWatchConnectivityCoordinator` polls once a second
    /// rather than observing, and CarPlay's Now Playing template was only ever
    /// reconfigured by CarPlay itself, so starting an audiobook *from the
    /// phone* left the car offering shuffle and repeat for it with no speed
    /// control, and left the Up Next button lit over an empty queue.
    ///
    /// A dictionary rather than an array so a token can remove one, which
    /// matters because the only current observer is a CarPlay coordinator and
    /// those are created and destroyed several times a day.
    @ObservationIgnored
    private var playbackObservers: [UUID: @MainActor (MediaID?) -> Void] = [:]

    /// Registers an observer of the current item, and returns the token that
    /// removes it again.
    ///
    /// Fires with the new `MediaID` whenever what is loaded changes, and with
    /// `nil` when playback stops — exactly what the controller reports.
    /// - Returns: a token for ``removePlaybackObserver(_:)``. Callers with a
    ///   lifetime shorter than the app's must keep it and use it.
    @discardableResult
    public func observePlayback(_ body: @escaping @MainActor (MediaID?) -> Void) -> UUID {
        let token = UUID()
        playbackObservers[token] = body
        return token
    }

    public func removePlaybackObserver(_ token: UUID) {
        playbackObservers.removeValue(forKey: token)
    }

    /// For tests, which would otherwise have to infer registration from a side
    /// effect somewhere else.
    var playbackObserverCount: Int { playbackObservers.count }

    private func notifyPlaybackObservers(_ id: MediaID?) {
        // Over a copy of the values: an observer is entitled to deregister
        // itself from inside its own callback, and mutating the dictionary
        // being iterated is how that turns into a crash.
        for observe in Array(playbackObservers.values) { observe(id) }
    }

    /// Registers an observer of downloads arriving or being removed, and
    /// returns the token that removes it again.
    ///
    /// **`DownloadManager.onSourcesChanged` is a single slot and this class
    /// holds it** — for swapping the player onto a file that has just finished
    /// downloading — so anything else that needs to know had no way to ask.
    /// The CarPlay Downloaded screen is the case that found it: `openDownloaded`
    /// read the manifests once and built a template, so a download finishing
    /// during a drive did not appear. That is the exact property that got the
    /// standalone Downloads *tab* deleted; the pushed screen inherited it with
    /// a shorter lifetime.
    ///
    /// Fires on the transitions — a part completing, an item being removed —
    /// and **not** on progress ticks, which arrive many times a second per
    /// transfer and would make this as expensive as the `persist()` on a
    /// progress callback that starved the store actor (§3.40).
    @discardableResult
    public func observeDownloads(_ body: @escaping @MainActor (MediaID) -> Void) -> UUID {
        let token = UUID()
        downloadObservers[token] = body
        return token
    }

    public func removeDownloadObserver(_ token: UUID) {
        downloadObservers.removeValue(forKey: token)
    }

    @ObservationIgnored
    private var downloadObservers: [UUID: @MainActor (MediaID) -> Void] = [:]

    var downloadObserverCount: Int { downloadObservers.count }

    private func notifyDownloadObservers(_ id: MediaID) {
        // Copied first, for the same reason as `notifyPlaybackObservers`.
        for observe in Array(downloadObservers.values) { observe(id) }
    }

    /// Whichever scene arrives first runs this; the other joins it.
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var attachTask: Task<Void, Never>?
    /// Whether servers have been handed to the stores at least once in this
    /// process. See `readyForTransport()`.
    @ObservationIgnored private(set) var hasAttachedServers = false
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    public init(
        servers: ServerStore = ServerStore(),
        player: PlaybackController = PlaybackController(),
        progress: ProgressCoordinator = ProgressCoordinator(),
        downloads: DownloadManager = .shared,
        listening: ListeningSettings = ListeningSettings(),
        lastPlayed: PlaybackSnapshotStore = PlaybackSnapshotStore(),
        review: ReviewPrompt = ReviewPrompt(),
        speakers: SpeakerStore = SpeakerStore(),
        // **No default, on purpose.** A default would be the real App Store
        // over `UserDefaults.standard`, and a test that built an `AppServices`
        // without thinking about it would spend the test host's own free
        // downloads, three per run, until every download test on that
        // simulator was refused. Every caller says which store it means.
        pro: ProStore
    ) {
        self.servers = servers
        self.player = player
        self.progress = progress
        self.downloads = downloads
        self.listening = listening
        self.lastPlayed = lastPlayed
        self.review = review
        self.speakers = speakers
        self.pro = pro
        #if canImport(WatchConnectivity)
        // Not an injected parameter: nothing about it is worth overriding in
        // a test, and the type does not exist to inject on macOS anyway.
        self.watchConnectivity = PhoneWatchConnectivityCoordinator(player: player)
        #endif
        // In `init`, not `prepare()`: iOS relaunches the app to deliver
        // finished downloads with no window, so nothing has called `prepare()`
        // by the time the session hands its events over.
        wireBackgroundDownloads()
        wirePurchases()
        wireServerRemoval()
        wireRemotePlay()
        wireServerReturn()
        #if canImport(Network)
        // Here, not in a view: a process a car launched with no window has
        // servers with two addresses as well, and on the road it should not
        // wait on the home one (`ServerStore.localNetworkInReach`).
        networkWatch = NetworkWatch(servers: servers)
        networkWatch?.start()
        #endif
        // Earlier builds wrote signed URLs, request headers and
        // Audiobookshelf's refresh token into the system's shared URL cache and
        // cookie jar. Nothing uses either now; this empties them (§3.73).
        //
        // **Off the main thread** (1.4, FI4): it was file deletes and a
        // cookie file rewritten before the first frame of every launch. The
        // one thing that could read either store waits for this to finish
        // (`LegacyHTTPState.ensurePurged`, `PinnedStream.playerItem`), so
        // the order does not rest on which task runs first.
        Task.detached(priority: .userInitiated) { LegacyHTTPState.ensurePurged() }
    }

    /// Runs a piece of work that has to finish with the app off the screen.
    ///
    /// The app sets this to take a background-task assertion
    /// (`BackgroundTime`), which Core cannot reach. Without one it is a plain
    /// task, which is what a test and Android want.
    @ObservationIgnored public var runInBackground: @MainActor (String, @escaping @MainActor () async -> Void) -> Void = { _, work in
        Task { await work() }
    }

    /// "Play", said to a player holding nothing, carries on with the last
    /// thing the listener was doing.
    ///
    /// **In `init`, like the two above it, and for the same reason.** The
    /// process this matters for has no window and no car scene: iOS woke or
    /// launched it in the background to deliver one remote command, the
    /// "play" a car sends when the phone connects, and whatever is not wired
    /// by the time `AppServices.shared` exists is not there to answer it.
    ///
    /// `.remoteCommand`: everything Siri's "play" is allowed, except starting
    /// a finished book over (`ResumeTrigger.remoteCommand`). The system
    /// sends this command to one app, the one that was playing last, so there
    /// is no other app's audio to stand aside for, and a button is a button:
    /// a press on a headset cannot be told from a car's own, and both mean
    /// play. Answered at once from the saved queues, which are read from disk
    /// when their store is made; the loading runs under a background
    /// assertion, because a process woken for one command is suspended again
    /// in moments unless audio has started, and a queue that is not
    /// downloaded waits for a server first.
    ///
    /// The closure is stored on `player` and captures `self` weakly: no cycle.
    private func wireRemotePlay() {
        player.onPlayWithNothingLoaded = { [weak self] in
            guard let self, !self.lastPlayed.resumables.isEmpty else { return false }
            self.runInBackground("Resume from a remote play") { [weak self] in
                guard let self else { return }
                // Long enough for a server in reach to say where the book was
                // left elsewhere, and to be there to be told how far it gets.
                await self.ready(within: self.remotePlayReadiness)
                await self.resume(for: .remoteCommand)
                // A play that gave up on its server is started if the server
                // answers soon (`wireServerReturn`), and that can only happen
                // in a process that is still running: the time iOS gives is
                // kept until it does, or until iOS takes it back, which
                // cancels this task.
                while !Task.isCancelled, self.player.isWaitingForServer() {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            return true
        }
        // The other half of the same rule, for a finished book that is already
        // loaded: see `PlaybackController.wouldStartFinishedBookOver`.
        player.isRecordedFinished = { [progress] id in
            progress.progress(for: id)?.isFinished == true
        }
    }

    /// How long a remote play waits for the app to be ready before it decides
    /// what to carry on with. Replaced by tests.
    @ObservationIgnored var remotePlayReadiness: Duration = .seconds(3)

    /// How long something the listener asked for waits for the servers to
    /// connect before it goes on and asks for its own (`serverForPlayback`,
    /// which waits a further fifteen seconds and then says why not).
    /// Replaced by tests.
    @ObservationIgnored var serverPatience: Duration = .seconds(5)

    /// Waits for the saved servers on behalf of something the listener asked
    /// for: not for ever.
    ///
    /// **`bootstrap()` has no limit of its own** (audit of 1.3, F8). It ends
    /// in `connectAll()`, which holds for up to two minutes on a network that
    /// is not there, and a car's "play" for a book that is not on the phone
    /// sat behind it: nothing played, and nothing was said, for longer than
    /// iOS keeps a background process alive. The connecting carries on behind
    /// this; only the waiting stops.
    private func waitBrieflyForServers() async {
        let connecting = Task { await self.bootstrap() }
        _ = await Self.answer(within: serverPatience) { await connecting.value }
    }

    /// A server coming into reach starts a play that gave up for want of it.
    ///
    /// **In `init`**: the process this matters for has no window and no car
    /// scene to notice that a server connected. The closure is stored on
    /// `servers` and captures `self` weakly: no cycle.
    private func wireServerReturn() {
        // A server that has moved between its home address and its main one
        // takes what is playing with it (`PlaybackController.serverMoved`).
        // Stored on `servers`, capturing `self` weakly, as below.
        servers.onServerMoved = { [weak self] _, _, route, oldStillAnswers in
            self?.player.serverMoved(oldStillAnswers: oldStillAnswers) { route.rebased($0) }
        }
        servers.onServerConnected = { [weak self] server in
            guard let self, self.player.isWaitingForServer() else { return }
            Task {
                // The server is handed to the stores first, for as long as the
                // first try was given: the coordinator has to hold it to ask
                // where the book was left elsewhere, and to be told how far
                // this gets. Without it the play started from the phone's own
                // record, whatever another device had done since. The player
                // looks again, after the wait, at whether this is still wanted.
                _ = await Self.answer(within: self.remotePlayReadiness) { await self.serversDidChange() }
                self.player.serverCameBack(providing: server.providedKinds)
            }
        }
    }

    /// Removing a server takes its downloads' resume data with it: each is a
    /// signed request, and the sign-in it carries has just been forgotten.
    ///
    /// A closure stored on `servers` capturing `downloads`, a different
    /// object: no cycle.
    private func wireServerRemoval() {
        servers.onServerRemoved = { [downloads] id in
            Task { await downloads.discardResumeData(forServer: id) }
        }
        // A server edited on its own page keeps its id (1.4). In order: what
        // was signed for the address it has left is stopped and forgotten;
        // the pages cached from there go; then the stores are handed the
        // server as it is now, which is also what lets its downloads start
        // again (`DownloadManager.attach`, then `resume`). `self` weakly, as
        // for `onServerMoved`: the closure is stored on `servers`.
        servers.onServerEdited = { [weak self] id in
            Task {
                guard let self else { return }
                await self.downloads.discardResumeData(forServer: id)
                await LibraryCache().removeAll(forServer: id)
                await self.serversDidChange()
            }
        }
    }

    /// Lets `ProStore` answer whether a new download may start.
    ///
    /// In `init` for the same reason as the line above: a background wake or
    /// the podcast sweep can ask before any scene has called `prepare()`, and
    /// with the question unanswered the manager admits everything.
    ///
    /// Both closures are stored on `downloads` and capture `pro`, a different
    /// object: no cycle.
    private func wirePurchases() {
        downloads.admits = { [pro] source in
            pro.admitsDownload(from: source)
        }
        downloads.onListenerDownloadQueued = { [pro] in
            pro.recordFreeDownload()
        }
    }

    /// Asks the App Store who owns Pro, and listens for that changing.
    ///
    /// Called by the app at launch, **and never by the unit-test host**: the
    /// first StoreKit call a process makes decides which App Store it talks
    /// to, so one made before a test's `SKTestSession` exists sends every
    /// later call to Apple's sandbox. Until this has answered, `pro.isPro` is
    /// what the App Store said last launch.
    public func startPurchases() {
        Task { [pro] in await pro.start() }
    }

    /// What `operation` returns, or `nil` if it has not answered within
    /// `limit`, in which case it is cancelled.
    nonisolated static func answer<T: Sendable>(
        within limit: Duration,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        // **Not a task group.** A group waits for every child before it
        // returns, and a child awaiting another task's value does not hear
        // its cancellation, so a limit on work that joins something shared
        // (`bootstrap()`, a token renewal) was no limit at all (§3.100).
        let (answers, continuation) = AsyncStream<T?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task { _ = continuation.yield(await operation()) }
        let clock = Task {
            try? await Task.sleep(for: limit)
            _ = continuation.yield(nil)
        }
        defer {
            work.cancel()
            clock.cancel()
            continuation.finish()
        }
        for await answer in answers { return answer }
        return nil
    }

    /// Wires the stores together and connects every saved server.
    ///
    /// Safe to call from both scenes and on every foreground: the work happens
    /// once, and later callers wait for the same result rather than starting a
    /// second round of authentication.
    public func bootstrap() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }
        let task = Task { [weak self] in await self?.performBootstrap() ?? () }
        bootstrapTask = task
        await task.value
    }

    /// Everything `bootstrap()` does that does **not** need a server.
    ///
    /// Split out because `bootstrap()` ends in `servers.connectAll()`, and a
    /// server that cannot be reached does not refuse quickly — it times out, up
    /// to two minutes. Everything before that line is local: closures being
    /// wired together, preferences read from `UserDefaults`, download manifests
    /// and saved positions read from disk. None of it should be behind a
    /// network wait, and in a car all of it is what there is.
    ///
    /// A CarPlay scene calls this first so the driver gets their downloads and
    /// their audio immediately, then joins `bootstrap()` for the rest. Safe to
    /// call from anywhere and any number of times: the work happens once.
    ///
    /// The order inside matters in one place only — `applyDownloadPreferences`
    /// is awaited before anything can restart a transfer, as it always was.
    public func prepare() async {
        if let prepareTask {
            await prepareTask.value
            return
        }
        let task = Task { [weak self] in await self?.performPrepare() ?? () }
        prepareTask = task
        await task.value
    }

    /// Everything work with no window needs before it starts: the local
    /// wiring, the servers connected, and those servers handed to the stores
    /// that act on them.
    ///
    /// **`bootstrap()` alone was not enough, and every such path called only
    /// that.** It connects the servers and hands them to nothing: the download
    /// manager and the progress coordinator receive them only in
    /// `serversDidChange()`, whose sole callers were the phone window's
    /// `.task(id:)` and the CarPlay scene. So a background refresh with
    /// auto-download on found the new episode and `DownloadManager.download`
    /// dropped it at its first `guard`; a relaunch for a background download
    /// could not start the next part; and a Siri command's position was never
    /// pushed. Safe to call from anywhere and more than once: `bootstrap()`
    /// runs once, and a repeated attach re-attaches the same servers.
    public func prepareForBackgroundWork() async {
        await bootstrap()
        await serversDidChange()
    }

    /// The same, for as long as a listener will wait: whether it was done in
    /// time. The work carries on behind either answer.
    ///
    /// Siri's Play waited for every server to connect, up to two minutes for
    /// one that is off, before starting a book that was on the phone (§3.100).
    @discardableResult
    public func ready(within limit: Duration) async -> Bool {
        let work = Task { await self.prepareForBackgroundWork() }
        return await Self.answer(within: limit) { await work.value } != nil
    }

    /// Ready for Next or Previous from Siri, Shortcuts or a widget
    /// (pre-submission hardening CC4).
    ///
    /// Every transport intent ran `prepareForBackgroundWork()`, which attaches
    /// the servers again each time: a library fetch for the finish rules, a
    /// fetch of every position, the download restarts and both repair passes.
    /// "Pause" waited on all of it, and offline that is up to two minutes per
    /// request, so Siri gave up with the audio still playing. Whatever is
    /// playing in this process got there through something that attached the
    /// servers already, so only a process that has never attached needs to.
    /// Pause and the skips need nothing at all: a cold process is playing
    /// nothing.
    public func readyForTransport() async {
        guard !hasAttachedServers else { return }
        await prepareForBackgroundWork()
    }

    /// Picks the download queue back up after iOS woke the app to deliver
    /// finished transfers, bounded so the system's completion handler is never
    /// held past the time a background wake is given.
    ///
    /// The queue beyond the first few parts exists only in memory, so after a
    /// relaunch it is rebuilt from the store by the retry pass, which also
    /// restarts anything a dead process left mid-transfer.
    func continueDownloadsInBackground(within limit: Duration = .seconds(20)) async {
        guard await ready(within: limit) else {
            DownloadLog.session.info("Servers were not ready in time; the rest of the queue waits for the next launch")
            return
        }
        await downloads.retryStalledDownloads()
    }

    private func wireBackgroundDownloads() {
        downloads.onBackgroundEventsDelivered = { [weak self] in
            await self?.continueDownloadsInBackground()
        }
    }

    private func performBootstrap() async {
        await prepare()
        await servers.connectAll()
        // Last, and unconditionally. A server that refused still ends the
        // launch: whatever went wrong is the failure banner's to explain, and
        // leaving this `false` would hold the splash to its ceiling on every
        // launch for anyone whose server is off.
        hasBootstrapped = true
    }

    /// Which step of `performPrepare` is running, for its own watch.
    @ObservationIgnored private var preparingStep = "starting"

    private func performPrepare() async {
        // The controller only asks; the coordinator decides.
        player.resolveStartPosition = { [progress, speakers, player] id in
            // Only for the item being started. This is asked for the one after
            // it as well, and that must not stop a speaker.
            if player.queue.current?.id == id,
               let place = await speakers.startPosition(for: id, isCue: player.isCueing) { return place }
            return await progress.startPosition(for: id)
        }
        player.onDurablePosition = { [weak self, progress, player, downloads] id, position, duration in
            progress.record(id, position: position, duration: duration)
            // The download limit rises again the moment streaming stops, and
            // nothing else would notice until a transfer happened to finish.
            // This fires on every pause, seek and stop as well as on the tick,
            // which is exactly when the answer changes.
            if !player.isStreaming {
                Task { await downloads.fillTransferSlots() }
            }
            // Piggy-backed on the position report rather than given a timer of
            // its own: this already fires every ten seconds and on every
            // meaningful transition, and it is the moment the position it needs
            // to record is known to be current.
            self?.recordLastPlayed()
            // Here because this is what runs in a car: the app is never opened.
            if id.kind.resumesPosition { Task { await self?.keepNextListen() } }
        }
        // The coordinator's first rule is that a remote position must never
        // rewind what is currently playing, and its second is that stopping
        // drains the outbox. Both were written and **neither was ever
        // connected** — `beginPlayback` and `endPlayback` had no callers at all,
        // so the coordinator never knew what was playing and never got its one
        // immediate flush.
        player.onActiveItemChanged = { [weak self, progress] id in
            if let id {
                progress.beginPlayback(of: id)
            } else {
                progress.endPlayback()
            }
            // Rolling from one track into the next has to move the snapshot with
            // it, or the car resumes the track you started the drive on.
            self?.recordLastPlayed()
            // And anything else that needs to know — see `observePlayback`.
            self?.notifyPlaybackObservers(id)
        }
        // A cue takes the place another device reached; see
        // `ProgressCoordinator.takesRemote`. Asked of the player each time,
        // so there is no second copy of "is it only cued" to fall behind.
        progress.activeItemIsOnlyCued = { [player] in player.isOnlyCued }
        progress.activeItemIsPaused = { [player] in player.isPaused }
        progress.onCueOutdated = { [player, progress] id in
            guard player.item?.id == id else { return }
            player.moveCue(to: ResumePolicy.startPosition(for: progress.progress(for: id), kind: id.kind))
        }
        // A pause is sent now: with no window, iOS suspends the app before
        // the next flush is due (see `PlaybackController.onPaused`).
        player.onPaused = { [weak self, progress] id in
            guard id.kind.resumesPosition else { return }
            self?.runInBackground("Send a paused position") { await progress.flushBeforeSuspension() }
        }
        // Shuffle and repeat are part of the saved queue, so a change to
        // either is saved at once, rather than at the next position report.
        player.onModesChanged = { [weak self] in
            self?.recordLastPlayed()
        }
        // Scrobble a completed play, for servers that count them. Failure is
        // deliberately silent: a play count is the least important thing this
        // app records, and a listener finishing an album on a flaky connection
        // should not see an error for it.
        player.onItemCompleted = { [weak self, servers, progress] id in
            // Sent now: with nothing playing, iOS suspends the app before the
            // next flush is due, and the server kept a place short of the end
            // until the app was next opened (§3.100).
            if id.kind.resumesPosition {
                self?.runInBackground("Send a finished position") { await progress.flushBeforeSuspension() }
            }
            Task {
                guard let server = servers.server(providing: id.kind),
                      await server.capabilities.recordsPlayCounts
                else { return }
                try? await server.scrobble(id)
            }
        }
        // The player can favourite what it is playing. Routed by the item's own
        // server rather than by whatever tab is selected — the mistake this
        // project has already made once, which sent `star` to Audiobookshelf and
        // got a refusal nothing surfaced.
        player.canFavourite = { [servers] id in
            servers.supportsFavourites(for: id.kind)
        }
        player.setFavourite = { [servers] id, favourite in
            guard let server = servers.server(providing: id.kind) else {
                throw ServerError.notAuthenticated
            }
            try await server.setFavourite(id, favourite: favourite)
        }
        // So the storage limit never deletes the audio being read from.
        downloads.currentlyPlaying = { [player] in player.item?.id }
        // And so the limit takes what has been played before what is part
        // heard: a recorded position that is not finished, or a place in a
        // queue the listener can carry on with (an album has no position).
        downloads.listeningState = { [progress, lastPlayed] id in
            if let known = progress.knownProgress[id] {
                if known.isFinished { return .played }
                if known.position > 0 { return .inProgress }
            }
            let queued = lastPlayed.resumables.contains { $0.entries.contains { $0.id == id } }
            return queued ? .inProgress : .untouched
        }
        // And so three transfers do not saturate the connection the player is
        // streaming through — see `DownloadConcurrency`.
        downloads.isStreaming = { [player] in player.isStreaming }
        // Downloaded parts play from disk. Applied here rather than in each
        // screen, so nothing can start a download-backed item and still stream
        // it — including CarPlay, which is where it matters most.
        player.prepareItem = { [downloads] item in
            await downloads.localise(item)
        }
        // A server that cannot be reached at all never gets as far as
        // `prepareItem` above — `resolveItem` throws before there is an item to
        // localise. This is the same fallback one level earlier: if the entry is
        // downloaded, play it from disk instead of failing outright.
        player.resolveOffline = { [downloads] entry in
            await downloads.offlineItem(for: entry.id)
        }
        // Swiping the mini player away is a decision about more than the
        // player: Home's Continue listening shelf offers saved queues back, so
        // an album put away deliberately has to stop being one. Only this
        // kind's slot — see `PlaybackSnapshotStore.forget(kind:)`.
        player.onDismissed = { [lastPlayed] kind in
            lastPlayed.forget(kind: kind)
        }
        // A downloaded file that will not open takes the item back to streaming,
        // and stops being offered as a download. Both halves are needed: without
        // the second, `prepareItem` above would swap the broken file straight
        // back in the next time the item was played.
        player.onPartUnplayable = { [downloads] id, part in
            Task { await downloads.markUnplayable(part: part, of: id) }
        }
        // Chapters a download was pinned too early to have captured, fetched
        // behind playback that already started from disk. Recorded so the
        // next play of the same book needs no server at all — see
        // `PlaybackController.enrichChapters`.
        player.onChaptersResolved = { [downloads] id, chapters in
            Task { await downloads.recordChapters(chapters, for: id) }
        }
        // "They came back, and something actually played." Deliberately hung
        // off audibility rather than `onActiveItemChanged`: that fires for a
        // silent cue, which is what this app does to itself on every launch
        // that has something to restore — so counting it would count launches
        // and call them listening. `recordListening` deduplicates within a
        // day, so an album does not count as twelve of them, and it fires for
        // CarPlay, the Watch and a Siri intent alike because they all come
        // through the same transport.
        player.onAudiblePlayback = { [weak self] in
            self?.review.recordListening()
        }
        // The other half of that, and the reason it is here rather than on a
        // screen: fetching chapters must not be the same request as opening a
        // play session. See `PlaybackController.resolveChapters`. Routed by the
        // id, so there is nothing for a screen to override and no way for a
        // stale capture to send one server's id to another.
        player.resolveChapters = { [servers] id in
            guard let server = servers.server(providing: id.kind) else {
                throw ServerError.notAuthenticated
            }
            return try await server.chapters(for: id)
        }
        // A stream that has outlived the credential in its URL, which only
        // happens on an Audiobookshelf that issues short-lived tokens (see
        // `MediaServer.refreshedTimeline`). Routed by the item's own server,
        // and bounded: this stands between a failure and the listener being
        // told, and with `waitsForConnectivity` an offline request would wait
        // two minutes.
        player.refreshStreams = { [servers] item in
            guard let server = servers.server(id: item.id.serverID) else { return nil }
            // Shorter for music, which moves on to the next track rather than
            // waiting for this one.
            let limit: Duration = item.kind.isSpokenWord ? .seconds(15) : .seconds(4)
            let answer = await Self.answer(within: limit) { () -> Result<Timeline?, any Error> in
                do {
                    if let timeline = try await server.refreshedTimeline(for: item) { return .success(timeline) }
                    // Nothing to renew, as far as the adapter knows. Asked
                    // whether the sign-in still works, which is the one thing
                    // a stream cannot say for itself; and an Audiobookshelf
                    // upgraded under a long-lived token learns here that it
                    // has gone, and has something to renew after all.
                    try await server.authenticate()
                    return .success(try await server.refreshedTimeline(for: item))
                } catch {
                    return .failure(error)
                }
            }
            guard let answer else { throw ServerError.network(detail: "timed out") }
            return try answer.get()
        }
        player.isStreamRefused = { url in await PinnedURLSession.refuses(url) }
        // The lock screen and CarPlay draw their cover from `NowPlayingPresenter`,
        // which has no server of its own and so could not resolve a `.remote`
        // reference — the one a downloaded track ends up carrying. Wired here
        // alongside every other closure that gives the player something only the
        // app as a whole knows.
        player.resolveArtworkURL = { [servers] artwork in
            await servers.artworkURL(for: artwork)
        }
        // A finished download replaces the stream under whatever is playing, and
        // a deleted one puts it back.
        //
        // **`[weak downloads]`, not `[downloads]`.** This closure is stored *on*
        // `downloads`, so capturing it strongly is a self-retain cycle — the
        // manager holds a closure that holds the manager, and neither can ever
        // deallocate. It survives today only because `AppServices` is a
        // singleton and nothing ever releases either object; it would leak the
        // whole download subsystem, its `URLSession` and its store the moment a
        // second `AppServices` was constructed, which is exactly what the tests
        // do. Every other closure here captures a *different* object than the
        // one it is stored on and is fine as it stands.
        downloads.onSourcesChanged = { [weak self, weak downloads, player] id in
            // The fan-out first, and unconditionally: everything below is about
            // the *player*, and a screen listing downloads needs to know a file
            // arrived whether or not it is the one playing.
            self?.notifyDownloadObservers(id)

            guard let downloads else { return }
            guard player.item?.id == id, let current = player.item else { return }
            // Loaded from disk with files missing: its timeline has no entry
            // for the part that just arrived, so there is nothing to swap. The
            // item is built again from what is on disk now (§3.91).
            if current.isMissingAudio {
                if let rebuilt = await downloads.offlineItem(for: id) {
                    player.adoptDownloadedParts(from: rebuilt)
                }
                return
            }
            let updated = await downloads.localise(current)
            player.adoptSources(from: updated.timeline)
        }

        // The player asks for these rather than holding its own copy, so the
        // settings screen and the transport cannot disagree. They previously
        // reached only the RSS engine and the lock screen, which is why turning
        // the skip interval up did nothing to the buttons on screen.
        player.listening = listening
        player.speedMemory = SpeedMemory()
        // Captures the player, not `self`, and is stored on `listening`, which
        // the player does not own: no cycle.
        listening.onSkipIntervalsChanged = { [player] in
            player.skipIntervalsChanged()
        }
        listening.onVolumeLevellingChanged = { [player] in
            player.refreshLevelVolume()
        }

        // Each step that can wait is named, and a watch reports the one it
        // is on if preparing takes more than five seconds. A CarPlay scene
        // once sat blank behind this for fourteen minutes before the system
        // killed the app (2026-09-27), and the log could not say where.
        preparingStep = "download preferences"
        let watch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            PlaybackLog.session.error(
                "Preparing has taken over 5s; still waiting on \(self.preparingStep, privacy: .public)"
            )
        }
        defer { watch.cancel() }

        await applyDownloadPreferences()
        preparingStep = "re-filing downloads"

        // **Before either read below, and this order is the point.**
        //
        // Everything on this device is filed under a `MediaID`, whose first
        // field is the server's local `UUID` — and that used to change every
        // time somebody signed in, which quietly detached a whole library from
        // its downloads, its positions and its saved queues in one go
        // (§3.53). `ServerStore` no longer does that; this puts back what was
        // orphaned while it did.
        //
        // All three stores, because all three are keyed the same way and a
        // listener who got their downloads back but not their place in the
        // album would rightly call that half a fix. Each store decides for
        // itself what it is safe to move; `soleServerIDByKind` is silent for
        // any kind with more than one candidate, so none of them is ever asked
        // to guess.
        //
        // It runs ahead of the reads because both of them cache: `refresh()`
        // publishes the manifest list every screen draws from, and
        // `loadLocalPositions` fills `knownProgress` for the rest of the
        // launch. Re-filing afterwards would be correct on disk and stale on
        // screen until the next launch.
        //
        // Local throughout — descriptors from `UserDefaults`, the rest from
        // disk — so a car with no signal gets its library back too.
        let savedServerIDs = servers.savedServerIDs
        let currentByKind = servers.soleServerIDByKind
        await downloads.adoptOrphanedServerIdentities(
            knownServerIDs: savedServerIDs,
            currentByKind: currentByKind
        )
        preparingStep = "re-filing positions"
        await progress.adoptOrphanedServerIdentities(
            knownServerIDs: savedServerIDs,
            currentByKind: currentByKind
        )
        lastPlayed.adoptOrphanedServerIdentities(
            knownServerIDs: savedServerIDs,
            currentByKind: currentByKind
        )

        // What is already on this device, read from disk. Both of these used to
        // happen only in `performAttach`, which runs *after* `connectAll()` —
        // so with no signal a CarPlay launch spent the whole timeout with an
        // empty manifest list, and every "Downloaded" screen in the car said
        // "No downloads on this device" over a phone full of them. They are
        // local reads; nothing about them needs a server to have answered.
        preparingStep = "reading downloads"
        await downloads.refresh()
        preparingStep = "reading positions"
        await progress.loadLocalPositions()
        preparingStep = "done"
    }

    /// Re-attaches everything that depends on which servers are live.
    ///
    /// Called whenever `ServerStore.connectedKinds` changes, so reconnecting a
    /// server restores its progress sync and its downloads without a relaunch.
    public func serversDidChange() async {
        // Waits for an attach already running, then always runs its own. Simply
        // joining would be wrong: the one in flight is attaching the servers as
        // they were *before* whatever just changed, and its result would be
        // mistaken for this call's.
        if let attachTask { await attachTask.value }
        let task = Task { [weak self] in await self?.performAttach() ?? () }
        attachTask = task
        await task.value
    }

    private func performAttach() async {
        await progress.attach(servers: servers.serversByKind)
        downloads.attach(servers: servers.serversByKind)
        hasAttachedServers = true

        await downloads.refresh()
        // Before the download work, which can spend a round trip asking a server
        // for a stalled part's URL: positions are on screen the moment Home
        // appears, and a restarted download is not.
        await progress.refreshAll()
        // Adopts anything the last launch left running and restarts parts that
        // are queued with nothing fetching them. Only once servers are attached:
        // a retry with no server to ask would spend the part's attempts on the
        // app not being ready.
        // Before `resume()`, which is what tries marked parts again: the
        // parts §3.98's fault deleted are marked here, once.
        await downloads.repairCondemnedParts()
        await downloads.resume()
        // Last, and only ever once: a one-shot repair of podcast manifests
        // that captured "2 hr ago" as their subtitle instead of the show's
        // name. Costs one browse per show on the launch it runs, nothing on
        // every launch after, and nothing at all for a device with no podcast
        // downloads. Behind everything above because it fixes a caption, and
        // the audio comes first.
        await downloads.repairPodcastMetadata()
        // And the covers for everything pinned before covers were downloaded
        // at all. Last for the same reason, and capped per launch — see
        // `DownloadManager.repairMissingArtwork`.
        await downloads.repairMissingArtwork()
    }

    /// Reads the preferences the settings screen writes through as they change.
    /// This is the launch that had no settings screen open.
    private func applyDownloadPreferences() async {
        let defaults = PlatformDefaults.standard
        downloads.preferredQuality = defaults.string(forKey: PreferenceKey.downloadQuality)
            .flatMap(DownloadQuality.init) ?? .original
        downloads.storageLimit = defaults.string(forKey: PreferenceKey.downloadStorageLimit)
            .flatMap(DownloadStorageLimit.init) ?? .unlimited
        // **Awaited, and before `resume()` restarts anything.** This was a
        // detached `Task` back when `setAllowsCellular` tore the session down
        // and rebuilding it was worth keeping off the launch path. It no longer
        // touches the session at all — and leaving it detached now races the
        // resume: the preference is what each request carries, so a part
        // restarted before this landed would go out marked Wi-Fi-only however
        // the switch was left.
        let allowsCellular = defaults.bool(forKey: PreferenceKey.downloadsAllowCellular)
        await downloads.setAllowsCellular(allowsCellular)
    }

    /// Resolves an entry for playback through the server that owns it.
    ///
    /// Every screen that starts playback needs this, and CarPlay needs it
    /// without a SwiftUI view in sight.
    // MARK: - Carrying on

    /// Records what is playing, so it can be picked up later.
    ///
    /// Never clears: the last thing you listened to stays the last thing you
    /// listened to, even after stopping. `PlaybackController.snapshot` is `nil`
    /// when there is no queue, so a stop cannot overwrite a good snapshot with
    /// an empty one.
    private func recordLastPlayed() {
        guard let snapshot = player.snapshot else { return }
        lastPlayed.save(snapshot)
    }

    /// Whatever resume is already deciding, so a second signal queues behind it
    /// rather than racing it.
    ///
    /// **Two of these used to run at once, and they did not agree.** A CarPlay
    /// connection and the phone's window coming up are separate scenes arriving
    /// within milliseconds of each other; each called its own restore path, each
    /// checked "is anything loaded yet" *before* awaiting a server, and each then
    /// called `player.play(entries:)`. `play` assigns the queue synchronously and
    /// then suspends to resolve the item, so two interleaved calls can leave the
    /// queue describing one thing and the loaded item another.
    @ObservationIgnored private var resumeTask: Task<ResumeDecision, Never>?

    /// Picks up where the listener left off.
    ///
    /// **The only way anything starts playing that the listener did not just
    /// tap.** There were three of these — a car path, a launch path and a Siri
    /// path — with three different ideas of what "where you left off" meant, and
    /// the disagreement between them is what put an album on in a car over a
    /// paused audiobook. The rule now lives in `ResumeRule`, in one place, with
    /// the trigger as a parameter; this method is only the part that cannot be
    /// tested without a device: reaching for the stores and driving the player.
    ///
    /// Serialised, so two scenes connecting at once cannot both load.
    @discardableResult
    public func resume(for trigger: ResumeTrigger) async -> ResumeDecision {
        let previous = resumeTask
        let task = Task { [weak self] () -> ResumeDecision in
            // Strictly after whatever was already deciding, rather than
            // alongside it. The wait is what makes the second caller's view of
            // `player.item` true rather than merely current.
            _ = await previous?.value
            guard let self else { return .declined(.nothingToResume) }
            return await self.performResume(for: trigger)
        }
        resumeTask = task
        // **Cancelled with its caller.** `await task.value` does not pass
        // cancellation on, so a resume whose background time had run out, or
        // whose car had gone, lived on and played whenever its server finally
        // answered (audit of 1.3, F8).
        let decision = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if resumeTask == task { resumeTask = nil }
        return decision
    }

    /// Downloads what the listener is part way through and what follows it, if
    /// they asked for that and there is anything new to ask about.
    @discardableResult
    public func keepNextListen() async -> Int {
        guard pro.keepsNextListen(), nextListen.isDue(progress: progress.knownProgress) else { return 0 }
        return await nextListen.run(server: servers.server(providing: .audiobook), progress: progress.knownProgress)
    }

    /// Brings what a speaker is playing back to the phone.
    public func carryOnHere() async {
        guard let kind = speakers.handover?.kind else { return }
        await prepare()
        prepareForPlayback()
        await speakers.carryOnHere(with: player, savedQueue: lastPlayed.snapshot(for: kind))
    }

    public func refreshHandover() async {
        guard let kind = speakers.handover?.kind else { return }
        await speakers.refreshHandover(savedQueue: lastPlayed.snapshot(for: kind))
    }

    /// What the speaker is on, as the phone knows it, for its cover.
    public var handoverEntry: MediaEntry? {
        guard let kind = speakers.handover?.kind else { return nil }
        return speakers.handoverEntry(savedQueue: lastPlayed.snapshot(for: kind))
    }

    private func performResume(for trigger: ResumeTrigger) async -> ResumeDecision {
        // Local only, and **before the decision is made**. Saved queues,
        // recorded positions and the download manifests all come off disk, and
        // the whole point of this path is that it answers in a tunnel. It used
        // to sit behind `bootstrap()` and therefore behind `connectAll()` — so
        // with no signal the car started nothing until the network came back,
        // minutes into the drive.
        await prepare()

        // A speaker has it (§3.101). Cueing it here as well would hide the way
        // to bring it back behind a paused copy of the same thing.
        if trigger == .appOpened, speakers.handover != nil { return .declined(.alreadyPlaying) }

        var finishedIDs = Set(
            progress.knownProgress.lazy.filter(\.value.isFinished).map(\.key)
        )
        // What is loaded and at its end is finished whatever the record says:
        // a book with only some of its files on the phone reaches the last of
        // them without being marked (§3.91), and a button must not start that
        // over either. The player's own answer, so the two cannot disagree.
        let loadedBefore = player.item?.id
        if !trigger.startsOverWhatIsFinished, player.wouldStartFinishedBookOver, let loadedBefore {
            finishedIDs.insert(loadedBefore)
        }
        let snapshots = lastPlayed.resumables
        // What a button plays in a finished book's place: see the rule.
        let partHeard = ResumeRule.partHeardOnDevice(
            progress: progress.knownProgress.values,
            saved: snapshots,
            entry: { [downloads] id in
                downloads.canPlayOffline(id) ? downloads.manifest(for: id)?.asMediaEntry : nil
            }
        )
        var decision = ResumeRule.decide(
            trigger: trigger,
            loaded: loadedBefore,
            isPlaying: player.isPlaying,
            isOtherAudioPlaying: player.isOtherAudioPlaying,
            snapshots: snapshots,
            partHeard: partHeard,
            finishedIDs: finishedIDs,
            isEnabled: listening.resumesInCar,
            carHasHadItsResume: player.carHasHadItsResume()
        )
        // Whatever it was: a cue because another app was playing is the
        // car's answer too, and the driver's to change.
        if trigger == .carConnected { player.carWasAnswered() }

        // **Every candidate, not just the winner.** The report this was rebuilt
        // from — "it resumed a playlist" when a book had been paused three
        // minutes earlier — could not be answered from the old line, which said
        // only what was chosen. Kind, age and finished-ness of everything on the
        // table is what settles that in one glance at a device log.
        let now = Date()
        let candidates = snapshots.map { snapshot -> String in
            let kind = snapshot.current?.id.kind.rawValue ?? "unusable"
            let age = Int(saturating: now.timeIntervalSince(snapshot.updatedAt))
            let finished = snapshot.current.map { finishedIDs.contains($0.id) } ?? false
            return "\(kind) \(age)s ago\(finished ? " (finished)" : "")"
        }.joined(separator: ", ")
        // `logDescription`, never `String(describing:)`: the latter prints the
        // whole `PlaybackSnapshot` inside a `.saved` decision and truncated
        // every field after it out of the log. See `ResumeTarget`.
        PlaybackLog.session.info(
            """
            Resume (\(String(describing: trigger), privacy: .public)): \
            \(decision.logDescription, privacy: .public) — \
            loaded: \(self.player.item?.id.kind.rawValue ?? "nothing", privacy: .public), \
            playing: \(self.player.isPlaying, privacy: .public), \
            other audio: \(self.player.isOtherAudioPlaying, privacy: .public), \
            saved: [\(candidates, privacy: .public)], \
            part way through on the phone: \(partHeard.count, privacy: .public)
            """
        )

        guard let target = decision.target else { return decision }

        switch target {
        case .loaded:
            // Already in the player at the right position: no server, no
            // reload, no round trip. This is the case that used to be thrown
            // away — the old car path went to the snapshot store even with the
            // listener's own paused book sitting in front of it.
            if decision.isCue {
                claimSessionIfSafe(for: trigger)
            } else {
                player.resume()
            }

        case let .saved(snapshot):
            // Only what is **not** already on the device needs a server, and
            // waiting for one that is unreachable is the bug this whole path was
            // reported for. A downloaded book resolves entirely from disk
            // through `resolveOffline`, wired in `prepare()` above.
            // **`canPlayOffline`, not `isDownloaded`.** A book missing a part
            // or two is not fully downloaded, but it still has hours of audio on
            // the phone and `offlineItem` plays them; gating on the stricter
            // "whole thing is here" sent exactly that book to `bootstrap()` and
            // sat it on `connectAll()` for the length of a tunnel (§3.58).
            if let current = snapshot.current, !downloads.canPlayOffline(current.id) {
                // Something asked for is not kept waiting on every server:
                // see `waitBrieflyForServers`. A resume nobody asked for (a
                // car connecting, the app opening) has nobody waiting, and
                // goes when the servers are there.
                if trigger.isExplicit {
                    await waitBrieflyForServers()
                } else {
                    await bootstrap()
                }
                // Re-checked after the suspension, and after every one below.
                // `bootstrap()` can take seconds against a slow server, and a tap
                // on anything playable in that window is a real choice by the
                // listener that must not be overwritten by this one.
                // "Anything else", because a finished book may be loaded
                // under the queue that is taking its place.
                guard player.item?.id == loadedBefore else { return .declined(.alreadyPlaying) }
                // **Decided again, now** (pre-submission hardening CC5). What
                // another app was doing was asked before that wait, which can be
                // two minutes, and a driver who started a podcast elsewhere in
                // it was played over: what §3.56 says must not happen. Through
                // the rule, with this one snapshot, so the target stays the same
                // and only play or cue can change.
                let now = ResumeRule.decide(
                    trigger: trigger,
                    loaded: nil,
                    isPlaying: player.isPlaying,
                    isOtherAudioPlaying: player.isOtherAudioPlaying,
                    snapshots: [snapshot],
                    finishedIDs: finishedIDs,
                    isEnabled: listening.resumesInCar
                )
                if now.isCue, !decision.isCue {
                    PlaybackLog.session.info("Resume became a cue while servers connected")
                    decision = .cue(target)
                }
            }
            // Whoever asked has stopped waiting: see `resume(for:)`.
            guard !Task.isCancelled else {
                PlaybackLog.session.info("Resume given up: whoever asked stopped waiting")
                return .declined(.noLongerWanted)
            }
            prepareForPlayback()
            // `resumeOffset` is `nil` for spoken word, which seeks itself through
            // `resolveStartPosition` and its server-side position, and the
            // snapshot's own `itemTime` for music, which has no other record of
            // where it got to.
            await player.play(snapshot, beginPaused: decision.isCue)
            if decision.isCue { claimSessionIfSafe(for: trigger) }
        }

        return decision
    }

    /// Takes the audio session for a cued item, when that is both wanted and
    /// safe.
    ///
    /// Wanted: only a car asks for it — see
    /// `ResumeTrigger.claimsSessionWhenCueing`. Safe: only when nothing else is
    /// playing, because activating a `.playback` session interrupts whoever
    /// holds one. The check is made here rather than inside the policy because
    /// it has to be true *now*, after everything above has awaited.
    private func claimSessionIfSafe(for trigger: ResumeTrigger) {
        guard trigger.claimsSessionWhenCueing, !player.isOtherAudioPlaying else { return }
        player.claimAudioSession()
    }

    /// Resumes one saved queue by name rather than "whichever was last".
    ///
    /// Home needs this because it offers **every** saved queue back, not only
    /// the newest — an album and a podcast are two separate things to carry on
    /// with, and tapping the album has to start the album rather than whatever
    /// happened to be played most recently. See `PlaybackSnapshotStore`.
    ///
    /// Not routed through `resume(for:)`: this one names its queue, so there is
    /// no decision to make. It is a tap.
    public func resume(_ snapshot: PlaybackSnapshot) async {
        guard snapshot.isUsable else { return }
        // Resuming the item already loaded rather than reloading it is the
        // difference between instant and a round trip to the server — the common
        // case by far, because launch has usually cued exactly this already.
        if player.item != nil, player.item?.id == snapshot.current?.id {
            player.resume()
            return
        }
        // Local first, always: everything `prepare()` does is a disk read, and
        // the closures it wires include the one that resolves a download.
        await prepare()
        // **And only what is not already here needs a server.** The same rule
        // `performResume` applies, and it was missing from the surface most
        // likely to be tapped: Home's Continue listening. `bootstrap()` ends in
        // `connectAll()`, which on a weak signal does not fail — it waits, up
        // to two minutes — so tapping a fully downloaded book on a walk sat
        // silent with its audio on the device the whole time.
        // `canPlayOffline`, not `isDownloaded`: a partially-downloaded book has
        // audio on disk to start from, and must not wait on `connectAll()` to
        // do it (§3.58).
        if let current = snapshot.current, !downloads.canPlayOffline(current.id) {
            // A tap, which gets an answer: the player says it is loading, and
            // then why not, and does not sit silent for two minutes.
            await waitBrieflyForServers()
        }
        prepareForPlayback()
        await player.play(snapshot, beginPaused: false)
    }

    public func prepareForPlayback() {
        player.resolveItem = { [servers] entry in
            let server = try await servers.serverForPlayback(of: entry.id.kind)
            return try await server.playbackItem(for: entry)
        }
    }

    /// Resolves from this device first, and only then from a server.
    ///
    /// The ordinary rule is the other way round, and deliberately so: a server's
    /// answer carries chapters, which a manifest has never held, so an audiobook
    /// resolved from disk alone would lose its chapter list. `prepareItem` then
    /// swaps the downloaded files in, and the listener gets both.
    ///
    /// It is the wrong way round for a car. There the server is the thing most
    /// likely to be unreachable, `resolveItem` is only found wanting *after* a
    /// round trip, and a weak signal makes that round trip slow rather than
    /// quick — so a driver choosing a track that is sitting on the phone waits
    /// on a network they do not need. This is what the Downloads screens use,
    /// for the same reason: the audio is already here.
    ///
    /// Still falls through to the server, so a partly-downloaded collection
    /// plays whole wherever there is signal to play the rest.
    public func prepareForOfflinePlayback() {
        player.resolveItem = { [servers, downloads] entry in
            if let offline = await downloads.offlineItem(for: entry.id) { return offline }
            let server = try await servers.serverForPlayback(of: entry.id.kind)
            return try await server.playbackItem(for: entry)
        }
    }
}

#if DEBUG
extension Showcase {
    /// An invented Music Assistant with `-quietcastSpeakers`, and none without:
    /// the App Store's pictures are of the app most people will have.
    @MainActor
    private static func showcaseSpeakers(defaults: any KeyValueStore) -> SpeakerStore {
        let isRequested = ProcessInfo.processInfo.arguments.contains("-quietcastSpeakers")
        if isRequested { defaults.set("http://192.168.1.10:8095", forKey: SpeakerStore.addressKey) }
        let sent = Mutex("")
        let volume = Mutex(35)
        return SpeakerStore(
            defaults: defaults,
            credentials: InMemoryCredentialStore(seed: isRequested ? [SpeakerStore.tokenID: .bearerToken("showcase")] : [:]),
            send: { _, _, body in
                let asked = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                let command = asked?["command"] as? String
                let arguments = asked?["args"] as? [String: Any]
                if command == "player_queues/play_media", let uri = arguments?["media"] as? String ?? (arguments?["media"] as? [String])?.first {
                    sent.withLock { $0 = String(uri.split(separator: "/").last ?? "") }
                }
                if command == "players/cmd/volume_set", let level = arguments?["volume_level"] as? Int {
                    volume.withLock { $0 = level }
                }
                let answer = switch command {
                case "player_queues/get": #"{"state":"playing","elapsed_time":4500,"current_item":{"media_item":{"provider_mappings":[{"item_id":""# + sent.withLock { $0 } + #""}]}}}"#
                case "players/all": #"[{"player_id":"a","name":"Bedroom","type":"player","available":true},{"player_id":"b","name":"Kitchen","type":"player","available":true,"playback_state":"playing","current_media":{"title":"Harbour Lights"}},{"player_id":"c","name":"Downstairs","type":"group","available":true},{"player_id":"d","name":"Garden","type":"player","available":false}]"#
                case "players/get": #"{"player_id":"a","type":"player","volume_level":\#(volume.withLock { $0 })}"#
                case "providers": #"[{"domain":"opensubsonic","instance_id":"music"},{"domain":"audiobookshelf","instance_id":"books"}]"#
                default: "null"
                }
                return (200, Data(answer.utf8))
            }
        )
    }

    /// Everything `AppServices` owns, pointed at the showcase: iOS's
    /// `-quietcastShowcase`, and every debug build on Android.
    @MainActor
    public static func makeServices(purchases: any PurchaseProviding) -> AppServices {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "quietcast-showcase", directoryHint: .isDirectory)
        // A fresh start each launch: a photograph should not depend on what
        // the last tour happened to leave playing.
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let (servers, defaults) = makeServers()
        return AppServices(
            servers: servers,
            progress: ProgressCoordinator(store: ProgressStore(directory: root.appending(path: "progress"))),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: root.appending(path: "downloads")),
                sessionIdentifier: "quietcast.showcase.downloads"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: root.appending(path: "last-played")),
            speakers: showcaseSpeakers(defaults: defaults),
            pro: ProStore(purchases: purchases, defaults: defaults)
        )
    }
}
#endif
