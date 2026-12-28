import Foundation
import Observation

/// The playback engine.
///
/// Replaces the RSS-era `PlaybackEngine`, which built a fresh `AVPlayer` per
/// episode and polled position every 15 seconds. Three differences matter:
///
/// 1. **Everything goes through `Timeline`.** Even a three-minute song, which is
///    the one-part case. That is what stops multi-file audiobooks becoming a
///    bolt-on: the transport, the scrubber and the resume position all speak
///    item time and never learn that files exist.
/// 2. **One queue player** (`AudioEngine`: `AVQueuePlayer` on Apple
///    platforms), so the next part or track is pre-inserted and plays
///    gaplessly rather than being loaded on demand at the boundary.
/// 3. **Two time observers.** A fast one drives the UI; a slow one marks
///    durable positions. Writing progress at UI frequency would burn battery,
///    and only sampling every 15 seconds loses up to 15 seconds of position on
///    a crash.
@Observable
@MainActor
public final class PlaybackController {

    public enum Status: Equatable {
        case idle
        case loading
        case playing
        case paused
        case failed(String)

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }

        /// The message, when there is one.
        ///
        /// Exists so a test can assert *that* something failed and *what* it
        /// names without pinning the exact sentence — which is localised, and
        /// therefore a statement about the device's language rather than about
        /// the behaviour.
        public var failureReason: String? {
            if case let .failed(reason) = self { return reason }
            return nil
        }
    }

    // MARK: - Observable state

    /// How many times something the listener asked for would not play. Moves
    /// on every failure, the same one twice included, which `status` cannot
    /// show: this is what a screen or the car watches to say so (§3.99).
    public private(set) var failureCount = 0
    /// The server that has to be signed in to again before what failed can
    /// play; `nil` when signing in would not help.
    public private(set) var signInNeeded: ServerKind?

    public private(set) var item: PlaybackItem? {
        // Every way an item becomes the one playing passes through here, a
        // gapless boundary included, so levelling cannot miss one.
        didSet { refreshLevelVolume() }
    }
    public private(set) var status: Status = .idle {
        didSet {
            if oldValue != status {
                NowPlayingTrace.note("status \(String(describing: oldValue)) -> \(String(describing: status))")
            }
            // Whatever set it playing, the item is no longer only cued.
            if status == .playing {
                isOnlyCued = false
                if oldValue != .playing { noteTransportUse() }
            }
            if status.isFailed {
                // A cue at launch makes no sound and was asked for by nobody,
                // so its failure is shown in the player and not announced.
                if !isCueing { failureCount += 1 }
            } else {
                signInNeeded = nil
                // Anything that takes the player out of the failure is the
                // listener, or a retry, having moved on from it.
                unreachablePlay = nil
            }
        }
    }
    /// Position within the item, not within the file being played.
    public private(set) var itemTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var speed: PlaybackSpeed = .x1
    public private(set) var queue = PlaybackQueue()
    /// The album, playlist or show the current queue was started from, when
    /// the caller knew one. See `play(entries:startingAt:from:)`.
    public private(set) var origin: MediaEntry? {
        didSet { refreshLevelVolume() }
    }
    /// Which seek is the newest. See `seek(to:from:)`.
    @ObservationIgnored private var seekToken = 0

    public var repeatMode: RepeatMode {
        get { queue.repeatMode }
        set {
            NowPlayingTrace.note("repeatMode = \(newValue), was \(queue.repeatMode)")
            queue.repeatMode = newValue
            schedulePrepareNext()
            remoteCommands.syncModes(shuffled: isShuffled, repeatMode: newValue)
            onModesChanged?()
        }
    }

    public var isShuffled: Bool { queue.isShuffled }

    /// Set when a sleep timer is running.
    public private(set) var sleepTimer: SleepTimer?
    /// Seconds left, for a timer counting down. `nil` for end-of-chapter.
    public private(set) var sleepRemaining: TimeInterval?
    /// Whether the timer is lowering the volume right now: its last thirty
    /// seconds. What the shake to extend listens for (1.3 F5).
    public private(set) var isSleepFading = false
    @ObservationIgnored private var sleepVolume: Float = 1
    /// Volume levelling's share of the player's volume (1.3 F8). See
    /// `applyVolume()`.
    @ObservationIgnored private var levelVolume: Float = 1

    public var isPlaying: Bool { status == .playing }

    /// Whether audio is being **fetched from a server** right now, as opposed
    /// to read off disk or not playing at all.
    ///
    /// The question downloads need in order to stay out of the way: a
    /// downloaded track competes with nothing, and neither does a paused one.
    /// Asked of the part actually loaded rather than of the item, because a
    /// part-downloaded book streams some parts and not others.
    public var isStreaming: Bool {
        guard isPlaying, let part = cursor?.currentPart else { return false }
        return !part.source.isLocal
    }

    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, itemTime / duration))
    }

    /// Whether a volume slider on the phone would do anything: false while
    /// audio goes to CarPlay, which sets its own. See `phoneSetsVolume(outputs:)`.
    public private(set) var phoneSetsVolume = true

    /// What the audio is coming out of, when it is not the phone's own
    /// speaker (`AudioSessionControlling.outputName`). Kept here and changed
    /// on a route change, so the Output sheet reads a value and no view asks
    /// the audio session anything.
    public private(set) var outputName: String?

    public var currentChapter: Chapter? {
        item?.chapter(at: itemTime)
    }

    // MARK: - Internals

    @ObservationIgnored let engine: any AudioEngine
    @ObservationIgnored private var cursor: TimelineCursor?
    /// The session's interruption and route events, held for this
    /// controller's life. See `AudioSessionControlling.observeEvents`.
    @ObservationIgnored private var sessionEvents: AnyObject?
    /// Whether this controller was actually sounding when the interruption
    /// began, so a call ending does not resume something the listener had
    /// already paused themselves before the phone ever rang.
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private let session: AudioSessionControlling
    @ObservationIgnored private let nowPlaying: NowPlayingPresenting
    @ObservationIgnored private let makeRemoteCommands: @MainActor (PlaybackController) -> any RemoteCommandsControlling
    @ObservationIgnored private lazy var remoteCommands: any RemoteCommandsControlling = makeRemoteCommands(self)

    /// Called roughly every 10 seconds of playback, and on every pause, seek and
    /// stop. Phase 6 hangs the sync outbox off this.
    @ObservationIgnored public var onDurablePosition: (@MainActor (MediaID, TimeInterval, TimeInterval) -> Void)?

    /// Fired when the listener, or anything else, pauses what was playing,
    /// after the position has been reported.
    ///
    /// **A pause with no window is the last thing the process does**
    /// (developer's iPhone, 2026-12-26, §3.108). A car's Pause to a process
    /// its own Play had launched: iOS suspended it eight seconds later, the
    /// push was due in fifteen, and the server kept a place fourteen seconds
    /// short until the app was next opened. Whoever sends positions sends
    /// this one now.
    @ObservationIgnored public var onPaused: (@MainActor (MediaID) -> Void)?

    /// Fired once when an item plays through to its end.
    ///
    /// Distinct from `onDurablePosition`, which reports where you are every ten
    /// seconds. This says the item is *done*, which is the only thing Subsonic
    /// can record — see `MediaServer.scrobble`.
    @ObservationIgnored public var onItemCompleted: (@MainActor (MediaID) -> Void)?

    /// Fired whenever what is loaded changes, and with `nil` when playback stops.
    ///
    /// The sync coordinator needs this for two things it could not do without it.
    /// A remote position must never rewind the item currently playing, which
    /// means knowing which item that is; and stopping is the moment the outbox
    /// should drain rather than wait out a timer. Both were written against these
    /// hooks and neither was ever connected, so the coordinator's "local wins
    /// during playback" rule had no idea what was playing.
    @ObservationIgnored public var onActiveItemChanged: (@MainActor (MediaID?) -> Void)?

    /// Called when shuffle or repeat changes, so the saved queue says so at
    /// once. The ten-second position report would carry it while playing; a
    /// change made while paused, just before the app is closed, was never
    /// written down at all.
    @ObservationIgnored public var onModesChanged: (@MainActor () -> Void)?

    /// Turns a browse entry into something playable. Injected because resolving
    /// costs a round trip on some servers and the controller must not know how.
    @ObservationIgnored public var resolveItem: (@MainActor (MediaEntry) async throws -> PlaybackItem)?

    /// Tried when `resolveItem` fails, before giving up.
    ///
    /// A server that cannot be reached must not mean a downloaded item cannot be
    /// played — that is the entire point of downloading it. Every screen sets
    /// `resolveItem` to ask its own store, and none of them know how to fall
    /// back to disk; set once here rather than duplicated in each one, so a
    /// screen added later cannot forget it the way every other "built once,
    /// wired nowhere" fault in this codebase started.
    @ObservationIgnored public var resolveOffline: (@MainActor (MediaEntry) async -> PlaybackItem?)?

    /// Where a newly started item should begin. Injected so the controller does
    /// not have to know about servers, outboxes or resume policy — it only asks.
    @ObservationIgnored public var resolveStartPosition: (@MainActor (MediaID) async -> TimeInterval)?

    /// The listener's skip intervals and starting speed.
    ///
    /// Set once by `AppServices`. The transport reads it rather than hard-coding
    /// its own numbers, which is what let Settings → Listening Controls drift
    /// out of agreement with the buttons on screen.
    @ObservationIgnored public var listening: ListeningSettings?
    /// The speed chosen for each book and show. `nil` in a test that has no
    /// use for it, and then every item starts at the default, as before 1.4.
    @ObservationIgnored public var speedMemory: SpeedMemory?

    /// Points the lock screen, CarPlay and headphone skip controls at the
    /// listener's intervals, the same ones the in-app buttons use.
    private func configureRemoteCommands(for kind: MediaKind?, caller: String = #function, file: String = #fileID, line: Int = #line) {
        NowPlayingTrace.note("configureRemoteCommands from \(NowPlayingTrace.site(caller, file, line))")
        remoteCommands.configure(
            for: kind,
            skipBack: listening?.skipBackSeconds ?? 15,
            skipForward: listening?.skipForwardSeconds ?? 30
        )
    }

    /// Re-applies the skip intervals after Settings changed them, so the next
    /// press of a lock-screen or steering-wheel button uses the new value
    /// rather than the one this item started with.
    public func skipIntervalsChanged() {
        configureRemoteCommands(for: item?.kind)
    }

    /// Last chance to alter an item before it plays.
    ///
    /// Downloads use it to swap completed parts for local files. Applied here
    /// rather than in each screen's resolver, so no screen can start a
    /// downloaded item and still stream it.
    @ObservationIgnored public var prepareItem: (@MainActor (PlaybackItem) async -> PlaybackItem)?

    /// Fired when a part of the playing item would not open, with its index.
    ///
    /// Downloads use it to stop claiming a file that does not play. Without it
    /// the fallback below would be undone on the next `localise`, which is every
    /// time the item is started — so the item would be permanently broken while
    /// the manifest went on reporting it downloaded.
    @ObservationIgnored public var onPartUnplayable: (@MainActor (MediaID, Int) -> Void)?

    /// Fired once a start has been confirmed to have made a sound.
    ///
    /// Two seconds after playback begins, and only when the player is genuinely
    /// running over a clock that has moved — see `reportAudibility`, which
    /// already had to work this out for the log.
    @ObservationIgnored public var onAudiblePlayback: (@MainActor () -> Void)?

    /// Fired when chapters were fetched for an item that started without them,
    /// so the download that had none can record them and never need this again.
    @ObservationIgnored public var onChaptersResolved: (@MainActor (MediaID, [Chapter]) -> Void)?

    /// Asks for an item's chapter marks *without* asking to play it.
    ///
    /// **Not `resolveItem`, and the difference is a record on the listener's
    /// own server.** `enrichChapters` used to resolve the whole item to read
    /// one field off it, and on Audiobookshelf resolving an item is
    /// `POST /api/items/{id}/play` — a play session, which lands in their
    /// listening history. So playing a *downloaded* book, the case this
    /// enrichment exists for and the one that touches the server for nothing
    /// else at all, opened a session of zero seconds every time. `MediaServer`
    /// has had `chapters(for:)` for exactly this reason since it was written,
    /// and says so in its own doc comment; this is the wire that was missing
    /// between them.
    ///
    /// Routed by the id, like every other resolver in the app, and set once by
    /// `AppServices` rather than per screen — there is nothing screen-specific
    /// about "which server owns this id", and a resolver installed per screen
    /// is what §3.28's stale-closure bug was made of.
    @ObservationIgnored public var resolveChapters: (@MainActor (MediaID) async throws -> [Chapter])?

    /// The item's timeline with its stream URLs signed afresh, or `nil` when
    /// its server has nothing to renew.
    ///
    /// A stream URL carries its credential in the query, and on an
    /// Audiobookshelf that issues only short-lived tokens that credential runs
    /// out an hour after it was signed, part way through a long book. A
    /// closure because only the app as a whole knows which server an item
    /// belongs to; `AppServices` wires it, with a time limit, since a failure
    /// must not wait on a server for long before it is reported. It throws
    /// what the server said when it was asked and would not, or did not answer.
    @ObservationIgnored public var refreshStreams: (@MainActor (PlaybackItem) async throws -> Timeline?)?

    /// Whether a server now refuses this stream URL, asked when a stream has
    /// stopped arriving. See `watchForRefusal`.
    @ObservationIgnored public var isStreamRefused: (@MainActor (URL) async -> Bool)?
    /// When to ask, counted from the last time. Replaced by tests.
    @ObservationIgnored var refusalChecks: [Duration] = [.seconds(1), .seconds(10), .seconds(30), .seconds(60)]
    @ObservationIgnored private var refusalWatch: Task<Void, Never>?

    /// The background chapter fetch, so a second item started before the first
    /// one's answer arrives cancels it rather than racing it.
    @ObservationIgnored private var chapterTask: Task<Void, Never>?

    /// The listener put this kind away deliberately — see `dismiss()`.
    ///
    /// A closure rather than a call to `PlaybackSnapshotStore`, for the same
    /// reason every other decision here is: the controller drives audio and
    /// does not know what else in the app is derived from what it was playing.
    /// `AppServices` owns that wiring.
    @ObservationIgnored public var onDismissed: (@MainActor (MediaKind) -> Void)?

    /// Turns an opaque `.remote` cover reference into a URL, for the lock
    /// screen and CarPlay.
    ///
    /// Set on this class rather than on the presenter directly because the
    /// presenter is constructed here — the same reason `remoteCommands` is
    /// owned here. Without it, `filling(_:from:)` below hands the presenter a
    /// `.remote` it cannot resolve and the lock screen shows no cover at all
    /// for a downloaded item.
    @ObservationIgnored public var resolveArtworkURL: (@Sendable (ArtworkRef) async -> URL?)? {
        didSet { nowPlaying.setArtworkResolver(resolveArtworkURL) }
    }

    /// The file this controller last handed the engine to play.
    ///
    /// The end of an item is matched against this. Without it the controller
    /// acted on *any* `AVPlayerItem` in the process finishing — see
    /// `engine(_:itemEnded:)`.
    @ObservationIgnored private(set) var playingPlayerItem: (any AudioEngineItem)?

    /// The file sitting behind the one playing — the next part of the
    /// current item, or the first part of `preparedNext`. Never both: the two
    /// cases are mutually exclusive, because nothing is prepared from the queue
    /// until the current item has no parts of its own left.
    ///
    /// **Held by reference because the alternative was to ask the player what it
    /// had moved on to, and that answer is not trustworthy at the moment it was
    /// being asked.** `handlePartEnded` and `adopt` both ran
    /// `adoptPlayingPlayerItem(player.currentItem)` from inside the
    /// end-of-item notification handler, on the assumption that `AVQueuePlayer`
    /// had already swapped `currentItem` by then. Nothing guarantees that
    /// ordering — the same "assumed rather than named" shape as §3.29's crash —
    /// and losing the race latched `playingPlayerItem` onto the file that had
    /// just *finished*. The next boundary's notification then matched nothing,
    /// `handlePartEnded` never ran, and playback rolled on with the screen
    /// frozen one track behind, pinned at that track's full duration because
    /// `TimelineCursor.update(offsetInPart:)` clamps to the part it knows.
    /// Reported from TestFlight as "the UI doesn't update and therefore gets
    /// stuck when trying to play track 3" — track 3 precisely because the first
    /// boundary is the only one `loadCurrentPart` sets up explicitly.
    ///
    /// It also replaced `didInsertPreparedNext`. A `Bool` recording that
    /// *something* was inserted cannot say *what*, so it could not be checked
    /// against the player, and two concurrent preparations could reset it
    /// between one another's insertions — queueing the same file twice.
    @ObservationIgnored private(set) var queuedPlayerItem: (any AudioEngineItem)?

    /// The next item, resolved ahead of time so its first file can be inserted
    /// into the player before the current one ends. Without this the gap between
    /// tracks is however long the next request takes.
    @ObservationIgnored private var preparedNext: PlaybackItem?
    /// Where `preparedNext` should start, resolved while preparing it.
    @ObservationIgnored private var preparedNextStart: TimeInterval = 0
    /// The preparation currently in flight, so a second one replaces it rather
    /// than racing it. Four public methods and every boundary can ask for a
    /// preparation, and two of them overlapping is what queued a track twice.
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    /// Incremented whenever what is playing changes.
    ///
    /// Preparation of the next item is asynchronous, so it can finish after the
    /// user has already skipped elsewhere. Without this check a stale result
    /// would be inserted into a player queue it no longer belongs to, and the
    /// wrong track would play gaplessly after the current one.
    @ObservationIgnored private var generation = 0
    /// Bumped by every request for something to play, **before** anything is
    /// awaited (pre-submission hardening CC3).
    ///
    /// `generation` moves only once `load` begins, which is after the resolve:
    /// so a tap on a book behind a slow server, then a tap on a downloaded
    /// album, played the album, and then the book's resolve came back and
    /// replaced it, with the queue still saying the album. Spamming Next on a
    /// slow server did the same. Every suspension on the way to `load` checks
    /// this, so only the latest request gets there.
    @ObservationIgnored private var playRequest = 0
    /// True between a stall and the buffer refilling, so recovery only restores
    /// the state the stall interrupted.
    @ObservationIgnored private var isStalled = false

    /// The part this controller has already moved onto a fallback source,
    /// because the one it was given would not play.
    ///
    /// What makes a *second* failure of the same part different from a first:
    /// by then both of its sources have been tried, so there is nothing left to
    /// recover to and stopping is the only remaining option — see
    /// `handleFailure`. Cleared whenever a different item starts, so it can
    /// never speak for one it does not describe.
    @ObservationIgnored private var recoveredPart: (id: MediaID, index: Int)?
    /// The part whose stream URLs were last signed afresh, and when. A part
    /// that fails again at once is handled as a failure; one that fails long
    /// afterwards has outlived its next token, and is renewed again.
    ///
    /// **It was once per part, and a one-file book has one part** (§3.99).
    /// Audiobookshelf 3.0 signs streams with a token that lasts an hour, so
    /// such a book was renewed at its first expiry and gave up at its second.
    /// The last thing in the queue has played out, and the player holds
    /// nothing (§3.100). Everything that would set a rate or move within the
    /// file has to load it again first, or it is a button that does nothing.
    @ObservationIgnored private var reachedEnd = false
    @ObservationIgnored private var renewedPart: (id: MediaID, index: Int, at: Date)?
    /// How soon after a renewal a failure is the file's and not the token's.
    /// Replaced by tests, which cannot wait a minute.
    @ObservationIgnored var renewalInterval: TimeInterval = 60
    /// Where the entry that failed to load was asked to start: the only
    /// record of an album's place until it loads. See `retryAfterFailure`.
    @ObservationIgnored private var failedStart: TimeInterval?
    /// A play the listener asked for that could not reach its server: which
    /// request, and when it gave up. See `serverCameBack(providing:)`.
    @ObservationIgnored private var unreachablePlay: (request: Int, kind: MediaKind, at: Date)?
    /// How long after giving up a server coming into reach still starts it.
    /// Two minutes is how long one connection attempt can itself wait for a
    /// network; past that, audio starting by itself is nobody's request.
    /// Replaced by tests.
    @ObservationIgnored var serverReturnWindow: TimeInterval = 120
    /// Whether what is loading was cued rather than played.
    @ObservationIgnored private(set) var isCueing = false
    /// Whether the loaded item has only been cued: put in the player without
    /// being played, and not moved by the listener since.
    ///
    /// **A cue is not listening.** Its place is where the item was left less
    /// the resume rewind, and the player's periodic observer fires as any item
    /// loads, so that place was reported as one the listener had reached:
    /// every launch moved a book five seconds back, on the server too, and a
    /// finished episode cued at 0:00 was written back as unplayed, which undid
    /// "finished" on the server from a phone nobody had touched (iPhone,
    /// 2026-12-26, §3.106). See `reportDurablePosition`.
    @ObservationIgnored public private(set) var isOnlyCued = false
    /// The `playRequest` a retry was made under. While it is the latest one
    /// and still loading, a second press waits for it.
    @ObservationIgnored private var retryRequest: Int?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    /// The pending "did sound actually start?" check. See `checkAudibility`.
    ///
    /// Single-shot and `[weak self]`, not a `while !Task.isCancelled` loop —
    /// two of those outlived their owners in the 2026-08-20 sweep and this is
    /// the same shape of thing.
    @ObservationIgnored private var audibilityCheck: Task<Void, Never>?
    /// The most recent audibility verdict, or `nil` if none has been reached
    /// since the last thing that started.
    ///
    /// Internal, and read by exactly one test. It is here because an
    /// instrumentation-only change has a failure mode of its own: if the check
    /// never actually runs — cancelled by a `generation` bump, or bailing on a
    /// guard — the next build produces no evidence at all and the round trip it
    /// was added to save is spent anyway. The test asserts it fires and that
    /// real audio is classified as audible, so a false `SILENT` cannot be the
    /// thing that greets the next report.
    @ObservationIgnored var lastAudibility: (context: String, audible: Bool)?
    /// When the player was last made again, so one restart of the audio
    /// service, announced several times over, makes it once.
    @ObservationIgnored private var lastPlayerRebuild: Date?
    private static let rebuildCoalescing: TimeInterval = 0.5
    /// The `generation` a dead player was last answered for. See
    /// `reviveIfPlayerIsDead`.
    @ObservationIgnored private var revivedGeneration: Int?
    /// True between asking the player to seek and the seek completing.
    @ObservationIgnored private var isSeeking = false
    /// - Parameters:
    ///   - engine: the player (`AVQueuePlayerEngine` on Apple platforms, where
    ///     `init(session:nowPlaying:)` supplies it).
    ///   - remoteCommands: the lock screen's and the car's buttons, made for
    ///     this controller and held by it. A factory because they call back
    ///     into it and must hold it weakly.
    public init(
        engine: any AudioEngine,
        session: AudioSessionControlling,
        nowPlaying: NowPlayingPresenting,
        remoteCommands: @escaping @MainActor (PlaybackController) -> any RemoteCommandsControlling
    ) {
        self.engine = engine
        self.session = session
        self.nowPlaying = nowPlaying
        self.makeRemoteCommands = remoteCommands
        engine.delegate = self
        observeSession()
        // Owned here so it cannot be forgotten. An earlier version left this to
        // the app to construct, and nothing did — so the lock-screen skip
        // buttons were drawn with no handler behind them.
        self.remoteCommands.activate()
    }

    // `isolated deinit` because the tasks are not Sendable and a nonisolated
    // deinit cannot touch them under Swift 6. The engine removes its own
    // observers as it goes, and `sessionEvents` removes the session's.
    isolated deinit {
        prepareTask?.cancel()
        chapterTask?.cancel()
    }

    // MARK: - Loading

    /// Loads an item and begins playing from `startAt` in item time.
    ///
    /// - Parameter startAt: where to begin. **`nil` means "wherever the listener
    ///   left it"**, which is the right default and was not the old one. The
    ///   parameter defaulted to `0`, and the two callers that hand over an
    ///   already-resolved item — the Downloads tab, and CarPlay's offline rows —
    ///   both took that default. So a downloaded book or episode, the one thing
    ///   in this app most likely to be long and listened to in stages, started
    ///   again from the beginning every time it was played from the screen that
    ///   exists to play downloads.
    /// - Parameter beginPaused: load everything and stop there, showing the item
    ///   in the mini player and on the lock screen without making a sound. This
    ///   is what "pick up where you left off" needs at launch: the listener gets
    ///   their album back one tap from playing, and an app they opened to check
    ///   something does not start blaring.
    /// - Parameter entry: the queue entry this item is. Pass the real one when
    ///   the caller has it — it carries the star, the track number and the
    ///   cover that a `PlaybackItem` has no field for. `nil` derives a
    ///   stand-in with `PlaybackItem.asMediaEntry`.
    public func play(
        _ item: PlaybackItem,
        as entry: MediaEntry? = nil,
        startAt itemTime: TimeInterval? = nil,
        beginPaused: Bool = false
    ) async {
        // **The queue has to describe what is playing.** This overload used to
        // leave `queue` untouched, on the reading that an already-resolved item
        // "bypasses the queue" — but nothing else in the controller believes
        // that. `handlePartEnded` asks `queue.peekNext` what follows, `next()`
        // advances it, `snapshot` refuses to answer while `item.id` and
        // `queue.current?.id` disagree, and `currentFavourite` reads the star
        // off `queue.current`. So a book started from its own page over a music
        // queue left every one of those answering for the *previous* album:
        // the book was never saved to Continue listening at all, "next" skipped
        // into a pop track, the end of the book rolled into one, the star
        // belonged to somebody else's song, and `prepareNext` resolved that
        // song through whichever server this item's kind names — which is the
        // `POST /api/items/<navidrome-track-id>/play → 404` in the device log
        // that found this.
        //
        // Left alone when the queue already names this item, which is the
        // `playCurrentQueueEntry` case — that one goes through `load` directly
        // and never reaches here, but a caller handing back the entry it is
        // already playing must not lose the rest of the album either.
        if queue.current?.id != item.id {
            origin = nil
            queue = PlaybackQueue(
                entries: [entry ?? item.asMediaEntry],
                startingAt: 0,
                repeatMode: queue.repeatMode
            )
            queue.setShuffled(false)
        }
        playRequest &+= 1
        await load(item, startAt: itemTime, beginPaused: beginPaused, request: playRequest)
    }

    /// Loads and plays an item whose queue is already correct.
    ///
    /// Separate from `play(_:as:startAt:beginPaused:)` so the queue path cannot
    /// clobber its own queue on the way through, and so no caller can reach the
    /// loading half without having settled what the queue is. `play(entries:)`
    /// assigns the queue and then comes here; everybody else goes through
    /// `play(_:as:)`, which assigns one for them.
    private func load(
        _ item: PlaybackItem,
        startAt itemTime: TimeInterval? = nil,
        beginPaused: Bool = false,
        request: Int
    ) async {
        guard request == playRequest else { return }
        guard !item.timeline.isEmpty else {
            status = .failed(CoreStrings.text("That item has no playable audio."))
            return
        }

        let start: TimeInterval
        if let itemTime {
            start = itemTime
        } else {
            start = await resolveStartPosition?(item.id) ?? 0
            guard request == playRequest else { return }
        }

        status = .loading
        generation &+= 1
        // A different item — or the same one started afresh — has no jump
        // behind it to take back.
        undoableSeek = nil
        recoveredPart = nil
        renewedPart = nil
        self.item = item
        duration = item.resolvedDuration
        // The item's own override wins; then what the listener last chose
        // for this book or this show (1.4, `SpeedMemory`); otherwise their
        // default, which used to be ignored entirely — every item started at
        // 1× however the setting was left.
        speed = item.defaultSpeed ?? speedMemory?.speed(for: item.id) ?? listening?.defaultSpeed ?? .x1

        var cursor = TimelineCursor(timeline: item.timeline)
        cursor.seek(toItemTime: start)
        self.cursor = cursor
        self.itemTime = cursor.itemTime
        isOnlyCued = beginPaused

        // **After the cursor, not before it.** This is what tells
        // `AppServices` to save the queue, and it used to fire immediately
        // after `self.item = item` — eight lines above `itemTime` catches up.
        // So the one write guaranteed to happen on every item start was made
        // with the *previous* item's position, against the new item's queue.
        // The `snapshot` guard cannot catch this one: by here `item` and
        // `queue.current` already agree, and only the number is stale.
        onActiveItemChanged?(item.id)

        // Spoken audio gets `.spokenAudio`, which ducks other audio differently
        // and is what CarPlay expects for books and podcasts.
        //
        // **Skipped entirely when cueing**, and that is the whole reason
        // `beginPaused` is not just "play then pause". `activate` calls
        // `setActive(true)` on a `.playback` session, which *interrupts whatever
        // else the phone is playing*. Cueing at launch has to be silent in both
        // senses: no sound from us, and no stopping the podcast someone already
        // had running in another app when they opened this one to look
        // something up. `resume()` activates instead, at the moment there is
        // actually something to hear.
        //
        // Awaited, off the main thread (forensic audit G9), and before the
        // rate is set below, so the sound never starts ahead of its session.
        // Two things can happen while it is awaited, and both are answered
        // after it: another item started (`generation` moved, so this load is
        // stale and stops), or the listener paused (`status` is `.paused`, so
        // the item loads and stays paused). Only `.paused` counts: the previous
        // item's observers are still attached until `loadCurrentPart`, and a
        // late buffer recovery of theirs can write `.playing` meanwhile.
        var startsPaused = beginPaused
        if !beginPaused {
            // **The song being left is still playing through this await**, and
            // its ticks were read through the new cursor: a skip 2.2s into one
            // song started the next at 2.2s, and told the car so, which then ran
            // ahead of the phone for the whole song (CarPlay, 2026-10-04). A
            // load is a seek, so its ticks are ignored the same way;
            // `loadCurrentPart` ends it.
            isSeeking = true
            seekToken &+= 1
            let requested = generation
            let isHeld = await activateSession(forSpokenWord: item.kind.isSpokenWord)
            guard generation == requested else { return }
            if status == .paused { startsPaused = true }
            // Refused: loaded at its place and left paused, never "playing"
            // without sound. See `standDownWithoutSession`.
            if !isHeld {
                startsPaused = true
                PlaybackLog.session.error("Not started: the system refused the audio session; left paused")
            }
        }

        loadCurrentPart(seekingTo: cursor.offsetInPart)
        if startsPaused {
            status = .paused
            // Not played, whoever stopped it: its place is where it was left
            // less the rewind, and nobody has listened from there (§3.106).
            isOnlyCued = true
        } else {
            engine.rate = Float(speed.rawValue)
            status = .playing
        }
        configureRemoteCommands(for: item.kind)
        updateNowPlaying()
        schedulePrepareNext()

        // **Whether it is playing from disk or from the server is the first
        // thing anyone asks of this line, and it did not say.** "Why is my
        // music buffering when I've downloaded the album?" cannot be answered
        // from a log that records only that something started: a downloaded
        // track and a streamed one looked identical, and the difference is the
        // entire question. Same lesson as the source-naming in `handleFailure`.
        let sources = item.timeline.isFullyLocal
            ? "downloaded"
            : (item.timeline.parts.contains(where: \.source.isLocal) ? "part-downloaded" : "streamed")
        PlaybackLog.engine.info(
            "\(startsPaused ? "Cued" : "Playing", privacy: .public) \(sources, privacy: .public) \(item.kind.rawValue, privacy: .public), \(item.timeline.parts.count, privacy: .public) part(s), from \(Int(saturating: start), privacy: .public)s"
        )

        // A cued item is *meant* to be silent; only a play is a claim that
        // sound should follow.
        if !startsPaused { checkAudibility("play") }
    }

    /// Whether this controller has an active audio session for the current item.
    ///
    /// Tracked rather than assumed, because a cued item deliberately has none —
    /// see `play(_:startAt:beginPaused:)`. Without this, resuming a cued album
    /// would set a rate on a player whose session was never configured for
    /// `.playback`, which is silence in the background and the wrong ducking in
    /// the foreground.
    @ObservationIgnored private var hasActiveSession = false
    /// Moves on every `stop()`, so an activation that finishes after the
    /// session was released does not mark it held again.
    @ObservationIgnored private var sessionEpoch = 0
    /// An activation `resume()` or `claimAudioSession()` started and has not
    /// heard back from, so a second tap does not start a second one.
    @ObservationIgnored private var isActivatingSession = false

    /// Answers whether the session was given. **Nothing may be said to be
    /// playing without it** (§3.107): see `standDownWithoutSession`.
    @discardableResult
    private func activateSession(forSpokenWord: Bool) async -> Bool {
        let epoch = sessionEpoch
        do {
            try await session.activate(forSpokenWord: forSpokenWord)
            if sessionEpoch == epoch { hasActiveSession = true }
            return true
        } catch {
            PlaybackLog.engine.error(
                "Audio session failed: \(LogSafe.describe(error), privacy: .public)"
            )
            return false
        }
    }

    /// Goes back to paused when the system will not give the audio session.
    ///
    /// **A rate was set anyway, and the player said it was playing** (iPhone,
    /// 2026-12-26). A server came back thirty seconds after a car's play had
    /// given up on it, in a process with no window, where iOS refuses the
    /// session (`560557684`, cannot interrupt others: the leave to start
    /// sound went with the command). Nothing sounded, `status` said
    /// `.playing`, and five minutes later the app opening on the car's screen
    /// was answered "already playing" over silence. Paused is true, shows the
    /// item where it would start, and leaves the next press, which carries
    /// its own leave, to start it.
    private func standDownWithoutSession() {
        engine.pause()
        status = .paused
        updateNowPlaying()
        PlaybackLog.session.error("Not started: the system refused the audio session; left paused")
    }

    // MARK: - What a car has already been answered

    /// When the car that is connected last had something decided for it: its
    /// own connection answered (`carWasAnswered`), or the listener playing or
    /// pausing with the car as the output.
    ///
    /// Here, beside the session, because "is a car the output" is the
    /// session's to say, and a car leaving is a route change this controller
    /// already hears.
    @ObservationIgnored private var lastCarUse: Date?

    /// How long that is remembered when the car was never seen to leave.
    ///
    /// A car that goes while the process is suspended sends it nothing, so
    /// without a limit a pause on the way home would be held against the car
    /// the next morning. From the *last* play or pause, so within a journey it
    /// is an hour after the driver last touched anything. A number chosen
    /// here, not measured.
    static let carMemory: TimeInterval = 60 * 60

    /// Whether the car has had its automatic resume: see `ResumeRule`.
    public func carHasHadItsResume(now: Date = Date()) -> Bool {
        guard let lastCarUse else { return false }
        return now.timeIntervalSince(lastCarUse) < Self.carMemory
    }

    /// A car's connection has been answered, whatever the answer was.
    public func carWasAnswered(now: Date = Date()) {
        lastCarUse = now
    }

    /// The listener played or paused. In a car, that is them having taken
    /// over there.
    private func noteTransportUse() {
        if !session.phoneSetsVolume { lastCarUse = Date() }
    }

    /// Whether **another app** is playing audio.
    ///
    /// Exposed from here because the session belongs to this controller and
    /// nothing else in the app should be reaching for `AVAudioSession` on its
    /// own — the same rule that put the category and the activation behind
    /// `AudioSessionControlling` in the first place. `ResumeRule` is the
    /// caller: nothing may start on its own over the top of another app.
    public var isOtherAudioPlaying: Bool { session.isOtherAudioPlaying }

    /// Takes the audio session for an item that is cued but not playing.
    ///
    /// **This is what makes a car's play button reach this app.** Publishing to
    /// `MPNowPlayingInfoCenter` says what is loaded; it does not make this the
    /// app the system routes a hardware transport button to. That follows the
    /// active audio session, so a cued item with no session leaves the steering
    /// wheel talking to whichever app held one last — which is how pressing play
    /// in a car started a video app's audio rather than the book sitting on the
    /// CarPlay screen.
    ///
    /// Silent by design: it sets no rate. It is still an interruption of
    /// anything else playing, though, so **the caller must have established that
    /// nothing else is** — see `ResumeTrigger.claimsSessionWhenCueing`.
    public func claimAudioSession() {
        guard let item, !hasActiveSession, !isActivatingSession else { return }
        isActivatingSession = true
        let requested = generation
        Task { [weak self] in
            guard let self else { return }
            let isHeld = await self.activateSession(forSpokenWord: item.kind.isSpokenWord)
            self.isActivatingSession = false
            guard self.generation == requested else { return }
            // Play was pressed while this was being taken: `resume()` said
            // `.playing` and left the rate to whoever was taking the session,
            // which was this, and this set none.
            if self.status == .playing {
                if isHeld { self.startRate("resume") } else { self.standDownWithoutSession() }
                return
            }
            // Republished so the state the system now associates with this
            // session is the paused item, at its real position, rather than
            // whatever the last app to hold it left behind.
            self.updateNowPlaying()
        }
    }

    /// Replaces the player's queue with the part the cursor points at, plus the
    /// one after it so the boundary is gapless.
    private func loadCurrentPart(seekingTo offset: TimeInterval) {
        reachedEnd = false
        isSeeking = offset > 0
        // A load is a seek too: it supersedes whatever seek was in flight, and
        // only its own completion may end the seeking state.
        seekToken &+= 1
        let token = seekToken
        guard let cursor, let part = cursor.currentPart else { return }

        // Anything queued ahead belonged to the previous arrangement.
        queuedPlayerItem = nil
        engine.removeAll()
        let playing = engine.makeItem(url: part.source.url)
        // Before the insert, so the `currentItem` watchdog sees an arrangement
        // that already agrees with itself rather than a boundary that never was.
        adoptPlayingPlayerItem(playing)
        engine.append(playing)

        // Only a part that follows on: nothing is queued across a hole.
        if let next = cursor.timeline.contiguousPart(after: part.index) {
            queuedPlayerItem = insert(url: next.source.url)
        }

        if offset > 0 {
            // The completion runs on the main actor, also for a seek a later
            // one overtook: hence the token. See `AudioEngine.seek`.
            engine.seek(to: offset) { [weak self] in
                guard let self, self.seekToken == token else { return }
                self.isSeeking = false
                self.updateNowPlaying()
            }
        }
    }

    // MARK: - Queue

    /// Plays a list of entries from a chosen position.
    ///
    /// This is what tapping a track in an album does: the whole album becomes
    /// the queue, so playback carries on rather than stopping after one track.
    /// - Parameter startAt: where to start the first item, or `nil` to ask
    ///   `resolveStartPosition`. Restoring a saved queue is the caller that needs
    ///   this: music has no server-side position for the coordinator to find, so
    ///   the offset has to be handed in. See `PlaybackSnapshot.resumeOffset`.
    /// - Parameter beginPaused: cue rather than play. See
    ///   `play(_:startAt:beginPaused:)`.
    public func play(
        entries: [MediaEntry],
        startingAt index: Int,
        startAt itemTime: TimeInterval? = nil,
        beginPaused: Bool = false
    ) async {
        await start(entries: entries, at: index, startAt: itemTime, beginPaused: beginPaused, origin: nil)
    }

    /// Plays a collection's entries and remembers the collection, so the player
    /// can say "Playing from" it and open it again, as Apple Music and Spotify
    /// both do. Only a caller that knows the collection passes one: a queue
    /// assembled from a shelf or a search has no single place it came from.
    public func play(
        entries: [MediaEntry],
        startingAt index: Int,
        from origin: MediaEntry
    ) async {
        await start(entries: entries, at: index, startAt: nil, beginPaused: false, origin: origin)
    }

    /// A saved queue, from where it got to, with the collection it was
    /// started from: "Playing from" used to be lost on every relaunch.
    ///
    /// **Shuffled and repeating as it was, too.** Both were lost on every
    /// relaunch (2026-10-04): this went through the same start as a new
    /// queue, which turns shuffle off and keeps the repeat of whatever was
    /// playing before, which after a relaunch is nothing. A file saved before
    /// either was recorded restores as it always did.
    public func play(_ snapshot: PlaybackSnapshot, beginPaused: Bool) async {
        await start(
            queue: snapshot.restoredQueue(repeating: queue.repeatMode),
            startAt: snapshot.resumeOffset,
            beginPaused: beginPaused,
            origin: snapshot.origin
        )
    }

    /// The same, from a place known better than the saved one: where a speaker
    /// has got to (§3.101).
    public func play(_ snapshot: PlaybackSnapshot, at itemTime: TimeInterval) async {
        await start(
            queue: snapshot.restoredQueue(repeating: queue.repeatMode),
            startAt: itemTime,
            beginPaused: false,
            origin: snapshot.origin
        )
    }

    /// A new queue: in its own order, unshuffled, repeating as the last one
    /// did.
    private func start(
        entries: [MediaEntry],
        at index: Int,
        startAt itemTime: TimeInterval?,
        beginPaused: Bool,
        origin: MediaEntry?
    ) async {
        var fresh = PlaybackQueue(entries: entries, startingAt: index, repeatMode: queue.repeatMode)
        fresh.setShuffled(false)
        await start(queue: fresh, startAt: itemTime, beginPaused: beginPaused, origin: origin)
    }

    /// Every queue starts here. The origin is set before anything is
    /// awaited, together with the queue it belongs to: set afterwards, it
    /// would land on whatever a tap had started in the meantime.
    private func start(
        queue newQueue: PlaybackQueue,
        startAt itemTime: TimeInterval?,
        beginPaused: Bool,
        origin: MediaEntry?
    ) async {
        guard !newQueue.isEmpty else { return }
        self.origin = origin
        queue = newQueue
        await playCurrentQueueEntry(startAt: itemTime, beginPaused: beginPaused)
    }

    /// Plays a single entry with no queue behind it.
    public func play(entry: MediaEntry) async {
        await play(entries: [entry], startingAt: 0)
    }

    private func playCurrentQueueEntry(
        startAt itemTime: TimeInterval? = nil,
        beginPaused: Bool = false
    ) async {
        guard let entry = queue.current else { return }
        isCueing = beginPaused
        failedStart = itemTime
        playRequest &+= 1
        let request = playRequest
        // Every `await` below can return after the listener asked for
        // something else; the request token says whether this one still counts.
        var isCurrent: Bool { request == playRequest }

        // **Disk first.** Asking the server first and only falling back on a
        // thrown error was a deliberate choice — "a listener tapping a specific
        // track wants the freshest thing the server has if it can answer at
        // all" — and it is wrong for the case it matters in. A downloaded track
        // still waited on a round trip before it made a sound, and
        // `waitsForConnectivity` means a weak connection does not fail that
        // request so much as hold it, for up to two minutes, with the audio
        // already on the device. Reported as "if I've downloaded an album, it
        // should have flawless playback no questions asked". `resolveNext`, the
        // gapless path, has always preferred disk for exactly this reason;
        // these two now agree.
        //
        // Metadata is the one thing the server knows better, and only chapters
        // differ in practice — nothing sets `defaultSpeed`, and `filling`
        // covers artwork. That used to buy the server a round trip for any
        // spoken-word item whose manifest had no chapters; it no longer does.
        // See below.
        if let resolveOffline, let offline = await resolveOffline(entry) {
            guard isCurrent else { return }
            // **A download with files missing is asked of the server first,
            // briefly** (§3.91). From disk alone it is only the parts that are
            // here, and that was taken even on a perfect connection: a book
            // still downloading played as a short book that never grew, and a
            // hole was skipped over. The server's answer has every part, and
            // `prepareItem` puts the downloaded ones in. Bounded, because a
            // weak signal does not refuse, it waits; after that, what is on
            // the device plays, as §3.90 meant.
            if offline.isMissingAudio, let whole = await wholeItem(for: entry) {
                guard isCurrent else { return }
                let start: TimeInterval
                if let itemTime {
                    start = itemTime
                } else if let resolveStartPosition {
                    start = await resolveStartPosition(whole.id)
                } else {
                    start = 0
                }
                await load(whole, startAt: start, beginPaused: beginPaused, request: request)
                return
            }
            guard isCurrent else { return }
            let filled = filling(offline, from: entry)
            let start: TimeInterval
            if let itemTime {
                start = itemTime
            } else if let resolveStartPosition {
                start = await resolveStartPosition(filled.id)
            } else {
                start = 0
            }
            guard isCurrent else { return }
            // **Never started where there is no audio.** Loading would clamp
            // to the end of the nearest file, and the next position report
            // would write that over where the listener really is.
            guard !filled.isMissingAudio || filled.timeline.covers(start) else {
                status = .failed(Self.notDownloadedMessage)
                PlaybackLog.engine.error(
                    "Not starting at \(Int(saturating: start), privacy: .public)s: that part is not downloaded and the server did not answer"
                )
                return
            }
            await load(filled, startAt: start, beginPaused: beginPaused, request: request)
            guard isCurrent else { return }
            // **Chapters are fetched behind playback, never in front of it.**
            //
            // This used to bail out of the offline path entirely when taking
            // it would lose a chapter list the server could still supply —
            // `wouldLoseChapters` — which reads as a fair trade and is not
            // one. It made a *fully downloaded audiobook* wait on the server,
            // and every manifest pinned before chapters were captured is in
            // that state, which is every audiobook on a device that has been
            // updated rather than set up fresh. On a weak signal the wait is
            // not a wait: `waitsForConnectivity` holds the request rather than
            // failing it, for up to two minutes, per attempt — reported as a
            // book that "kept switching between trying to connect to my server
            // and trying to play". The Downloads tab was unaffected, because
            // `prepareForOfflinePlayback` resolves from disk in `resolveItem`
            // itself and never reaches this comparison, which is exactly why
            // playing the same book from Downloads worked and resuming it did
            // not.
            //
            // So: play the file that is already here, now, and go and get the
            // chapters afterwards. They arrive within a second on a working
            // connection and never at all on a dead one, and neither outcome
            // can stop the audio any more.
            // Fetch a fresh list when the download has none, **or** when the
            // ones it captured do not cover the audio — a book whose chapters
            // were authored against a different edition than the files, which
            // the server may since have had corrected (§3.90). The mismatch
            // case is gated on a fully-local timeline so the comparison is
            // against the whole book: a partly-downloaded book's timeline is
            // shorter than its chapters by design, which is not this fault.
            if entry.id.kind.isSpokenWord,
               filled.chapters.isEmpty
                || (filled.timeline.isFullyLocal && !filled.chapters.span(filled.resolvedDuration)) {
                scheduleChapterEnrichment(for: filled.id)
            }
            return
        }

        guard isCurrent, let resolveItem else { return }
        do {
            var item = filling(try await resolveItem(entry), from: entry)
            guard isCurrent else { return }
            if let prepareItem {
                item = await prepareItem(item)
                guard isCurrent else { return }
            }
            // Ask where to start only when the caller has not said. This is what
            // stops a book you are eight hours into restarting from zero.
            let start: TimeInterval
            if let itemTime {
                start = itemTime
            } else if let resolveStartPosition {
                start = await resolveStartPosition(item.id)
            } else {
                start = 0
            }
            await load(item, startAt: start, beginPaused: beginPaused, request: request)
        } catch {
            // A request superseded while it failed says nothing about what
            // is playing now.
            guard isCurrent else { return }
            if let resolveOffline, let resolved = await resolveOffline(entry) {
                guard isCurrent else { return }
                // Same artwork fill-in as the gapless path: a manifest that
                // never captured a cover must not cost the listener one when
                // the queue entry in hand knows it.
                let offline = filling(resolved, from: entry)
                PlaybackLog.engine.info(
                    "Resolve failed for \(entry.id.description, privacy: .private(mask: .hash)); playing from disk instead"
                )
                let start: TimeInterval
                if let itemTime {
                    start = itemTime
                } else if let resolveStartPosition {
                    start = await resolveStartPosition(offline.id)
                } else {
                    start = 0
                }
                guard isCurrent else { return }
                guard !offline.isMissingAudio || offline.timeline.covers(start) else {
                    status = .failed(Self.notDownloadedMessage)
                    return
                }
                await load(offline, startAt: start, beginPaused: beginPaused, request: request)
                return
            }
            guard isCurrent else { return }
            // What was playing before is no longer what the screen names, so
            // it does not go on sounding under a failure.
            engine.pause()
            fail(error, title: entry.title, kind: entry.id.kind)
            // Worth starting by itself if the server answers soon: a play, not
            // a cue, and a server that could not be reached. Not one whose
            // waiting was cut off (`cancelled`): that is the time for it
            // running out, and it must not start after that.
            if !beginPaused, case .network? = error as? ServerError {
                unreachablePlay = (request, entry.id.kind, Date())
            }
            PlaybackLog.engine.error(
                "Resolve failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// Says why something will not play. The error used to be logged and
    /// "Couldn't load" said whatever it was, so an expired sign-in looked the
    /// same as a missing file (§3.99).
    private func fail(_ error: any Error, title: String, kind: MediaKind) {
        let serverError = error as? ServerError
        let server = ServerKind.allCases.first { $0.providedKinds.contains(kind) }
        if serverError?.isAuthenticationFailure == true, let server {
            status = .failed(CoreStrings.text("Sign in to \(server.displayName) again to play \(title)."))
            signInNeeded = server
        } else if serverError.map(ServerStore.isWorthRetrying) ?? (error is CancellationError) {
            // A wait for the server that was cut off is the same thing said
            // sooner: it was not reached.
            status = .failed(CoreStrings.text("Couldn't reach your server to play this."))
        } else {
            status = .failed(CoreStrings.text("Couldn't load \(title)."))
        }
        updateNowPlaying()
    }

    /// Whether a play gave up for want of its server recently enough that the
    /// server answering would still start it.
    public func isWaitingForServer(now: Date = Date()) -> Bool {
        guard let waiting = unreachablePlay, status.isFailed, waiting.request == playRequest else { return false }
        return now.timeIntervalSince(waiting.at) <= serverReturnWindow
    }

    /// A server has come into reach: starts what was asked for and could not
    /// reach it.
    ///
    /// **Nothing played when the server came back** (audit of 1.3, F8). A
    /// car said "play" in a car park, the book was not on the phone, the
    /// failure was said, and from then on only another press would do,
    /// though the signal returned a few seconds up the road.
    ///
    /// Once, and only while it is still what the listener is waiting for:
    /// the same request (anything chosen since has replaced it), still failed
    /// (a pause or a dismissal has not), no other app playing, and soon
    /// enough (`serverReturnWindow`). A cue is never started this way: nobody
    /// asked for its sound.
    @discardableResult
    public func serverCameBack(providing kinds: [MediaKind], now: Date = Date()) -> Bool {
        guard let waiting = unreachablePlay, kinds.contains(waiting.kind) else { return false }
        let isStillWanted = isWaitingForServer(now: now)
        unreachablePlay = nil
        guard isStillWanted, !isOtherAudioPlaying else { return false }
        PlaybackLog.engine.info("The server answers again; starting what could not reach it")
        retryAfterFailure()
        return true
    }

    /// Tries again what failed, from where it was.
    ///
    /// **Play did nothing after a failure** (§3.99): it set a rate on a file
    /// the player had already given up on and said it was playing, so a book
    /// whose token had expired stayed silent however often a car or a thumb
    /// pressed play. Loaded again from the queue, so a download, a new
    /// sign-in or a signal that has come back is used.
    private func retryAfterFailure() {
        let isLoaded = item != nil && (queue.current == nil || queue.current?.id == item?.id)
        let start = isLoaded ? itemTime : failedStart
        PlaybackLog.engine.info("Play was pressed after a failure; loading it again")
        status = .loading
        let requested = playRequest
        retryRequest = requested + 1
        Task { [weak self] in
            // Something else was chosen before this began.
            guard let self, self.playRequest == requested else { return }
            if self.queue.current != nil, self.resolveItem != nil {
                await self.playCurrentQueueEntry(startAt: start)
            } else if let item = self.item {
                self.isCueing = false
                self.playRequest &+= 1
                await self.load(item, startAt: start, request: self.playRequest)
            }
        }
    }

    /// What the player says when it reaches audio that is neither on the
    /// device nor reachable.
    static var notDownloadedMessage: String {
        CoreStrings.text("This part isn't downloaded, and your server can't be reached.")
    }

    /// How long a part-downloaded item waits for the server before playing
    /// what it has. Longer than a home server needs; short enough not to read
    /// as a hang in a tunnel.
    static let wholeItemBudget: Duration = .seconds(4)

    /// The entry with every part, from the server, downloaded parts swapped
    /// in; `nil` when the server does not answer within `wholeItemBudget`.
    private func wholeItem(for entry: MediaEntry) async -> PlaybackItem? {
        guard let resolveItem else { return nil }
        let prepareItem = prepareItem
        let resolving = Task { @MainActor () -> PlaybackItem? in
            guard var item = try? await resolveItem(entry) else { return nil }
            if let prepareItem { item = await prepareItem(item) }
            return item
        }
        let timeout = Task {
            try? await Task.sleep(for: Self.wholeItemBudget)
            resolving.cancel()
        }
        let item = await resolving.value
        timeout.cancel()
        guard let item, !Task.isCancelled, !item.isMissingAudio else { return nil }
        return filling(item, from: entry)
    }

    /// The audio ran out at a file that is not here: a hole in a download, or
    /// its missing end. Never a finish, and never skipped past in silence.
    ///
    /// The position is reported as it stands, the start of what is missing,
    /// which is the truth. Then the server is asked once more for the whole
    /// item, since signal may have come back since this one was loaded; with
    /// it, playback carries on into the missing part as a stream.
    private func handleMissingAudio() {
        guard let item, let cursor else { return }
        engine.pause()
        let position = cursor.timeline.itemTime(
            partIndex: cursor.partIndex,
            offsetInPart: cursor.currentPart?.duration ?? cursor.offsetInPart
        ) ?? cursor.itemTime
        itemTime = position
        onDurablePosition?(item.id, position, duration)
        status = .loading
        updateNowPlaying()
        PlaybackLog.engine.info(
            "Reached audio that is not downloaded at \(Int(saturating: position), privacy: .public)s; asking the server"
        )
        guard let entry = queue.current, entry.id == item.id else {
            status = .failed(Self.notDownloadedMessage)
            return
        }
        let requested = generation
        let request = playRequest
        Task { [weak self] in
            guard let self else { return }
            let whole = await self.wholeItem(for: entry)
            guard self.generation == requested, self.playRequest == request else { return }
            guard let whole else {
                self.status = .failed(Self.notDownloadedMessage)
                self.updateNowPlaying()
                return
            }
            await self.load(whole, startAt: position, beginPaused: false, request: request)
        }
    }

    /// Takes in parts of the playing item that have finished downloading
    /// since it was loaded with some missing, so a book started early in its
    /// download grows as the files arrive.
    public func adoptDownloadedParts(from updated: PlaybackItem) {
        guard var cursor, var current = item, current.id == updated.id, current.isMissingAudio else { return }
        guard updated.timeline.parts.count > cursor.timeline.parts.count,
              updated.timeline.part(at: cursor.partIndex)?.source == cursor.currentPart?.source
        else { return }
        let offset = cursor.offsetInPart
        let index = cursor.partIndex
        cursor = TimelineCursor(timeline: updated.timeline, partIndex: index, offsetInPart: offset)
        self.cursor = cursor
        current.timeline = updated.timeline
        current.wholeDuration = updated.wholeDuration
        item = current
        duration = current.resolvedDuration
        // The file behind the one playing may now be the next part.
        if let next = cursor.timeline.contiguousPart(after: index) {
            queuedPlayerItem = insert(url: next.source.url)
        }
        updateNowPlaying()
        PlaybackLog.engine.info("Adopted newly downloaded part(s) into the playing item")
    }

    /// Skips to the next queue entry.
    public func next() async {
        guard queue.advance() != nil else {
            // **A book or an episode with nothing after it is stepped
            // through, never jumped to its end** (§3.91). The line below is
            // right for the last song of an album and ruinous for a book:
            // the position became the book's length, which is "finished",
            // and that was pushed to the server. iOS's lock screen does not
            // offer Next for spoken word, but a headset, Android's
            // notification and car, and the Siri intent all do.
            if let item, item.kind.isSpokenWord {
                if item.chapter(after: itemTime) != nil {
                    skipToNextChapter()
                } else {
                    skip(by: listening?.skipForwardSeconds ?? 30)
                }
                return
            }
            // End of the queue with repeat off: stop cleanly at the end rather
            // than looping or leaving a stale item on the lock screen.
            pause()
            seek(to: duration)
            return
        }
        await playCurrentQueueEntry()
    }

    /// Steps back, or restarts the current item.
    ///
    /// Within the first few seconds it goes to the previous track; after that it
    /// restarts the current one. Every music player behaves this way, and it is
    /// what stops a mis-tap losing your place in a long track.
    public func previous(restartThreshold: TimeInterval = 3) async {
        // **Spoken word goes back a chapter, or a skip: never to zero.**
        // "Restart the track" on a book eleven hours in is the loss of the
        // listener's place, on this device and, once pushed, on the server
        // (§3.91). Only at the very start does it step back in the queue, as
        // for music.
        if let item, item.kind.isSpokenWord, itemTime > restartThreshold {
            if let chapter = item.chapter(before: itemTime, restartThreshold: restartThreshold) {
                seek(to: chapter.start)
            } else {
                skip(by: -(listening?.skipBackSeconds ?? 15))
            }
            return
        }
        if itemTime > restartThreshold {
            seek(to: 0)
            return
        }
        guard queue.goBack() != nil else {
            seek(to: 0)
            return
        }
        // Stepping back to a previous track plays it from the start, not from
        // wherever it was last left.
        await playCurrentQueueEntry(startAt: 0)
    }

    // MARK: - Editing the queue

    /// Puts something directly after what is playing.
    ///
    /// `prepareNext` is re-run after every one of these because the controller
    /// resolves one entry ahead to make the transition gapless, and all four
    /// operations can change what that entry is. Without it, queueing something
    /// to play next would still be followed by whatever was pre-loaded before.
    public func playNext(_ entry: MediaEntry) {
        queue.playNext(entry)
        schedulePrepareNext()
    }

    /// Adds to the end.
    public func addToQueue(_ entry: MediaEntry) {
        queue.append(entry)
        schedulePrepareNext()
    }

    /// Skips to the nth item of Up Next.
    ///
    /// The offset→entry-index translation lives here rather than in a view
    /// because it has to travel through `order`, and every screen that shows Up
    /// Next would otherwise reimplement it: `upNext` is a window starting one
    /// past `position` in `order`, while `jump(to:)` indexes `entries`.
    public func jumpToUpNext(offset: Int) async {
        guard offset >= 0 else { return }
        let orderPosition = queue.position + 1 + offset
        guard queue.order.indices.contains(orderPosition) else { return }
        await jumpToQueueEntry(at: queue.order[orderPosition])
    }

    public func removeFromUpNext(at offset: Int) {
        queue.removeFromUpNext(at: offset)
        schedulePrepareNext()
    }

    public func moveUpNext(from source: Int, to destination: Int) {
        queue.moveUpNext(from: source, to: destination)
        schedulePrepareNext()
    }

    /// Starts a queue from a single entry when nothing is playing, so "Play
    /// next" from a cold player does something rather than silently filling a
    /// queue with no current item.
    public func playNextOrStart(_ entry: MediaEntry) async {
        if queue.isEmpty || item == nil {
            await play(entry: entry)
        } else {
            playNext(entry)
        }
    }

    public func addToQueueOrStart(_ entry: MediaEntry) async {
        if queue.isEmpty || item == nil {
            await play(entry: entry)
        } else {
            addToQueue(entry)
        }
    }

    // MARK: - Favourites

    /// Whether what is playing is favourited, and whether that can be asked.
    ///
    /// `nil` means there is nothing to answer for — no queue entry, or a server
    /// with no favourites at all. The player draws no star for `nil` rather than
    /// an unfilled one, because an unfilled star is a promise that tapping it
    /// will do something.
    ///
    /// Answered from the **queue entry**, not from the selected Library tab.
    /// That distinction has already cost this project once: search spans every
    /// server, so a music result can be on screen with Audiobooks selected, and
    /// answering from the tab sent the request to Audiobookshelf, which refused
    /// it, and nothing changed on screen.
    public var currentFavourite: Bool? {
        guard let entry = queue.current, canFavourite?(entry.id) == true else { return nil }
        return entry.isFavourite
    }

    /// Whether the server behind an id stores favourites. Injected, because the
    /// controller must not learn which servers exist.
    @ObservationIgnored public var canFavourite: (@MainActor (MediaID) -> Bool)?
    /// Writes a favourite through to the server that owns the item.
    @ObservationIgnored public var setFavourite: (@MainActor (MediaID, Bool) async throws -> Void)?

    /// Favourites, or unfavourites, whatever is playing.
    ///
    /// Optimistic: the star flips immediately and is put back if the server
    /// refuses. A star that waits on a round trip before moving reads as a
    /// missed tap, and gets tapped again.
    @discardableResult
    public func toggleCurrentFavourite() async -> Bool {
        guard let entry = queue.current, let setFavourite, canFavourite?(entry.id) == true else {
            return false
        }
        let wanted = !entry.isFavourite
        queue.replace(entry.id, with: entry.settingFavourite(wanted))
        do {
            try await setFavourite(entry.id, wanted)
            return true
        } catch {
            queue.replace(entry.id, with: entry)
            PlaybackLog.engine.error(
                "Favourite failed: \(LogSafe.describe(error), privacy: .public)"
            )
            return false
        }
    }

    public func setShuffled(_ shuffled: Bool) {
        NowPlayingTrace.note("setShuffled(\(shuffled)), was \(isShuffled)")
        queue.setShuffled(shuffled)
        refreshLevelVolume()
        schedulePrepareNext()
        remoteCommands.syncModes(shuffled: shuffled, repeatMode: repeatMode)
        onModesChanged?()
    }

    public func jumpToQueueEntry(at index: Int) async {
        guard queue.jump(to: index) != nil else { return }
        await playCurrentQueueEntry()
    }

    /// Resolves the following entry so its audio can be queued before it is
    /// needed.
    ///
    /// This used to have no offline fallback at all — `try? await
    /// resolveItem(next)` either succeeded or silently left `preparedNext`
    /// `nil`, on the reasoning that "failure is silent — it only costs the
    /// gapless transition." That was true for an outright, fast failure: the
    /// track would still play, just with an audible gap, because
    /// `handlePartEnded` falls through to the slower `next()` path when
    /// nothing was pre-inserted. It was not true for a *weak* connection,
    /// which is the ordinary case for a downloaded album played on a walk:
    /// `resolveItem` does not fail fast there, it hangs — for as long as the
    /// request takes to time out — with no fallback in flight and nothing
    /// else running to recover. The gap became a stall a listener had to
    /// notice and manually resume, and once, not the exception: this ran on
    /// every single track boundary for the length of the album, since every
    /// one needed the same network round trip.
    /// Starts a preparation, replacing any already running.
    ///
    /// Every caller goes through this rather than making its own `Task`.
    /// `handlePartEnded` used to start one and then call `adopt`, which started
    /// another, so two ran concurrently over the same fields — and because each
    /// begins by clearing "already inserted", the loser could clear that flag
    /// *after* the winner had inserted and then insert the same file a second
    /// time. The player was left holding two copies of the next track, which it
    /// duly played twice while the queue had moved on once.
    private func schedulePrepareNext() {
        prepareTask?.cancel()
        prepareTask = Task { [weak self] in await self?.prepareNext() }
    }

    private func prepareNext() async {
        preparedNext = nil
        preparedNextStart = 0

        guard let next = queue.peekNext else { return }
        // Repeat-one replays the same file; no need to resolve it again.
        if queue.repeatInEffect == .one { return }

        let requested = generation
        let resolved = await resolveNext(next)
        guard generation == requested, !Task.isCancelled else { return }

        preparedNext = resolved
        // Where it should begin, asked now because `handlePartEnded` runs
        // synchronously and cannot await an answer. A track is always zero; a
        // book or a podcast part-way through is not, and adopting one gaplessly
        // used to restart it — then push that zero over the server's real
        // position, losing the listener's place for good.
        if let resolved, let resolveStartPosition {
            preparedNextStart = await resolveStartPosition(resolved.id)
        } else {
            preparedNextStart = 0
        }
        // A second suspension point, and the bug this one actually was:
        // `generation` was checked after the first await and never again.
        // If the current item finishes *during* this second await —
        // realistic for a short track, and this queue is full of them —
        // `handlePartEnded` takes the no-preparation fallback path in the
        // meantime, which calls `play(_:)` on the *next* item directly and
        // bumps `generation` itself. This task then resumed with a stale
        // `preparedNext` describing a track that was, by then, already
        // playing — and inserted a second, duplicate copy of it into the
        // queue while marking it "ready", which is what left `self.item`
        // one track behind whatever `AVQueuePlayer` was actually sounding,
        // and eventually stopped the queue outright once that duplicate
        // played through with nothing coherent prepared behind it.
        guard generation == requested, !Task.isCancelled else { return }
        insertPreparedNextIfReady()
    }

    /// `resolveOffline` is tried first here, not only as a fallback on
    /// failure — it is a local disk lookup with no network involved, so a
    /// downloaded item resolves fast and reliably regardless of signal
    /// strength. `playCurrentQueueEntry` tries the server first and falls
    /// back on a thrown error instead, which is right there: a listener
    /// tapping a specific track wants the freshest thing the server has if
    /// it can answer at all. Preparing the *next* item ahead of time has no
    /// such reason to prefer the network — nothing is lost by using the
    /// file already on disk, and everything is lost by waiting on a request
    /// that, on a weak connection, may not fail so much as hang.
    private func resolveNext(_ entry: MediaEntry) async -> PlaybackItem? {
        if let resolveOffline, let offline = await resolveOffline(entry) {
            return filling(offline, from: entry)
        }
        guard let resolveItem, let resolved = try? await resolveItem(entry) else { return nil }
        return filling(resolved, from: entry)
    }

    /// Fills in artwork the offline path had no way to know.
    ///
    /// `DownloadManager.offlineItem` builds an item from the manifest alone —
    /// that is the whole point of a downloads screen — and a manifest whose
    /// `artworkURL` was never captured yields `.none`. Because `resolveNext`
    /// deliberately prefers the offline lookup, that is the *normal* path for
    /// every track after the first: the track tapped by hand came from the
    /// server and showed its cover, and the one rolled into gaplessly a moment
    /// later showed a grey letter tile. Both TestFlight screenshots of the next
    /// track show exactly that, and "Where's the album artwork?" was the note
    /// attached to one of them.
    ///
    /// The queue entry knows, because browsing is where covers come from. Taken
    /// as a copy with one field changed rather than rebuilt field by field —
    /// the by-hand copy is how a `MediaEntry` here once silently dropped every
    /// field added after it was written.
    ///
    /// The album likewise: a track downloaded before albums were captured
    /// has none on disk, and the queue entry it was played from does.
    private func filling(_ item: PlaybackItem, from entry: MediaEntry) -> PlaybackItem {
        var filled = item
        if item.artwork == .none, entry.artwork != .none {
            filled.artwork = entry.artwork
        }
        if item.album == nil, entry.id == item.id {
            filled.album = entry.album
        }
        if item.replayGain == nil, entry.id == item.id {
            filled.replayGain = entry.replayGain
        }
        return filled
    }

    /// Queues the prepared item's first file behind what is playing, but only
    /// once the current item has no parts of its own left to play.
    ///
    /// **Replaces rather than appends.** Preparation can legitimately run more
    /// than once for the same boundary — a queue edit, a shuffle, a repeat-mode
    /// change — and appending each time left the player holding several copies
    /// of the same track. Keeping the reference makes "already queued" a fact
    /// that can be checked against the player instead of a `Bool` two
    /// concurrent preparations could disagree about.
    private func insertPreparedNextIfReady() {
        guard let preparedNext,
              let cursor,
              cursor.timeline.part(after: cursor.partIndex) == nil,
              let firstPart = preparedNext.timeline.parts.first
        else { return }
        // A download missing its end stops there; the next entry must not be
        // sitting behind it to roll into.
        if let item, item.isMissingAudio, cursor.timeline.duration < duration - Timeline.seamTolerance { return }

        queuedPlayerItem = insert(url: firstPart.source.url)
    }

    /// Puts a file at the back of the player's queue, taking out whatever this
    /// controller had queued there before.
    ///
    /// Never removes the file that is sounding. `queuedPlayerItem` is by
    /// construction the one *behind* it, and every boundary clears it as it is
    /// adopted — but the boundary can be in flight: the player may have rolled
    /// on to it while the watchdog's hop to the main actor is still pending, so
    /// the player's own opinion is checked as well as this controller's.
    private func insert(url: URL) -> any AudioEngineItem {
        if let queuedPlayerItem,
           queuedPlayerItem !== playingPlayerItem,
           queuedPlayerItem !== engine.currentItem {
            engine.remove(queuedPlayerItem)
        }
        let playerItem = engine.makeItem(url: url)
        engine.append(playerItem)
        return playerItem
    }

    // MARK: - Transport

    public func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    /// Asked for when something outside the app says "play" and the player
    /// holds nothing. Answers whether anything will start.
    ///
    /// `AppServices` sets this, in its `init`, to carry on with the last
    /// saved queue. A closure rather than a call because the saved queues,
    /// the servers and the downloads are not this controller's to know about.
    @ObservationIgnored public var onPlayWithNothingLoaded: (@MainActor () -> Bool)?

    /// Whether the listener has finished this item, as far as this device
    /// knows. Injected, like `resolveStartPosition`: the answer lives with the
    /// recorded positions, which the controller does not hold. Wired in
    /// `AppServices.init`, beside `onPlayWithNothingLoaded`, for the same
    /// reason: the command that asks arrives with no window.
    @ObservationIgnored public var isRecordedFinished: (@MainActor (MediaID) -> Bool)?

    /// Whether playing what is loaded would start a finished book or episode
    /// over, with nothing after it to go on to.
    ///
    /// Two ways to be there. It has just played out in this process
    /// (`reachedEnd`). Or it was loaded already finished, which puts it at its
    /// beginning (`ResumePolicy.startPosition`), as opening the app does with
    /// the newest queue: the same book, one process later, and the half the
    /// first guard never saw (audit of 1.3, F1).
    ///
    /// **Not "is it marked finished".** A server's rule gives the mark some
    /// seconds before the end, so a book paused in its last minute carries it
    /// and still has its last words to play.
    var wouldStartFinishedBookOver: Bool {
        guard let item, item.kind.isSpokenWord, queue.peekNext == nil else { return false }
        if reachedEnd { return true }
        return itemTime < 1 && !isPlaying && isRecordedFinished?(item.id) == true
    }

    /// Play, from a lock screen, a headset, a steering wheel or the car
    /// itself. Answers whether there was anything to play.
    ///
    /// **A car that connects says "play" to the app that was playing last, and
    /// that is the whole of how Spotify and Apple Music carry on by
    /// themselves.** Nothing launches a CarPlay scene until the driver opens
    /// the app on the car's screen; what does arrive, to a process iOS wakes
    /// or launches in the background for it, is this command. It used to go
    /// to `resume()`, which returns at once when nothing is loaded, and the
    /// command was answered `.success`: a process relaunched since the
    /// listener last played anything was asked to play, did nothing, and said
    /// it had (the developer's car, 2026-11-14). state-of-the-app.md §3.92.
    @discardableResult
    public func remotePlay() -> Bool {
        // A book that has finished is not started over by a car or a headset
        // that sends "play" for its own reasons: that would take the finished
        // mark off it, here and on the server. The app's own button does.
        //
        // **And the press is not left unanswered** (§3.107): silence for
        // five seconds costs the app the car. The rule is asked what is part
        // way through in the book's place, and declines if nothing is.
        if wouldStartFinishedBookOver {
            _ = onPlayWithNothingLoaded?()
            return true
        }
        if item != nil || (status.isFailed && queue.current != nil) {
            resume()
            return true
        }
        // Something is already on its way in: a tap, or the last press.
        if status == .loading { return true }
        return onPlayWithNothingLoaded?() ?? false
    }

    /// The same, for a button that is one button: pause if sounding, and
    /// otherwise everything `remotePlay()` does.
    @discardableResult
    public func remoteTogglePlayPause() -> Bool {
        if isPlaying {
            pause()
            return true
        }
        return remotePlay()
    }

    public func resume() {
        if status.isFailed, item != nil || queue.current != nil {
            retryAfterFailure()
            return
        }
        // A retry is on its way; a rate now would go to the file that failed.
        guard !(status == .loading && retryRequest.map { $0 >= playRequest } == true) else { return }
        guard let item else { return }
        // Play at the end is "again", from the beginning (§3.100). It set a
        // rate on an empty player: a pause button over silence.
        // With more in the queue (a sleep timer stopped it here), on to that.
        if reachedEnd {
            if queue.peekNext != nil {
                Task { await next() }
                return
            }
            seek(to: 0)
        }
        isCueing = false
        guard hasActiveSession else {
            // A cued item has no session yet: this is the first moment it is
            // wanted, and the first moment it is fair to interrupt anything
            // else playing. The session is taken off the main thread and the
            // rate set only once it is held (forensic audit G9); `status` says
            // `.playing` at once because that is what the listener asked for.
            // It is still only cued until it sounds (`startRate`): a pause in
            // this moment has no place to report.
            let wasOnlyCued = isOnlyCued
            status = .playing
            isOnlyCued = wasOnlyCued
            guard !isActivatingSession else { return }
            isActivatingSession = true
            let requested = generation
            Task { [weak self] in
                guard let self else { return }
                let isHeld = await self.activateSession(forSpokenWord: item.kind.isSpokenWord)
                self.isActivatingSession = false
                // A pause, a stop or another item while it was taken wins.
                guard self.generation == requested, self.status == .playing else { return }
                guard isHeld else {
                    self.standDownWithoutSession()
                    return
                }
                self.startRate("resume")
            }
            return
        }
        startRate("resume")
    }

    /// Sets the player going at the listener's speed and says so.
    private func startRate(_ context: String) {
        engine.rate = Float(speed.rawValue)
        status = .playing
        updateNowPlaying()
        checkAudibility(context)
    }

    public func pause() {
        noteTransportUse()
        engine.pause()
        status = .paused
        // Take the position from the player rather than the last observed tick.
        // Pausing suppresses further ticks, so a stale value here is what the
        // lock screen would show until playback resumed — and at the start of an
        // item that value is zero, which is why the scrubber jumped to 0:00.
        syncItemTimeFromPlayer()
        reportDurablePosition()
        updateNowPlaying()
        // A cue has reported nothing, so there is nothing to send.
        if let item, !isOnlyCued { onPaused?(item.id) }
    }

    /// What is playing, in a form that survives a relaunch.
    ///
    /// Lives here because the queue's play order is the controller's business —
    /// `position` indexes `order`, not `entries`, and anything outside that
    /// wanted to persist a queue would have to re-derive that relationship and
    /// eventually get it wrong.
    ///
    /// `nil` when there is nothing playing, so a caller cannot accidentally save
    /// an empty queue over a good one.
    public var snapshot: PlaybackSnapshot? {
        guard !queue.isEmpty, let current = queue.current else { return nil }
        // **The queue and the position are updated at different moments, and
        // between them this describes a queue the position does not belong to.**
        //
        // `play(entries:startingAt:)` assigns `queue` synchronously and then
        // *awaits* — a disk read, or a server round trip. For the whole of that
        // window `queue.current` is the track just tapped while `item` and
        // `itemTime` are still the thing that was playing before it. Any tick
        // landing in there built a snapshot of the new queue at the old item's
        // position, and `PlaybackSnapshotStore` files by the queue's kind — so
        // tapping a music track while eight hours into an audiobook wrote
        // `itemTime: 29426` into the **music** slot.
        //
        // That is not cosmetic. Music has no server-side position;
        // `resumeOffset` returns this number and it is the only record that
        // exists of where an album got to. A real device log cued the album at
        // `29426s` into a 270-second track, which `TimelineCursor` clamps to the
        // end — the album's place, silently destroyed. Same damage as §3.34,
        // through a different door.
        //
        // Refusing to answer while the two disagree is right rather than
        // merely safe: there is no correct snapshot to give during that window,
        // and the next tick — a few hundred milliseconds later, with both
        // settled — writes the true one.
        guard let item, item.id == current.id else { return nil }
        // From the queue itself, so its shuffle and repeat are saved with it.
        var snapshot = PlaybackSnapshot(queue: queue, itemTime: itemTime, updatedAt: Date())
        snapshot.origin = origin
        return snapshot
    }

    /// Stops, and forgets the queue this was playing.
    ///
    /// What swiping the mini player down means, as against what `stop()`
    /// means. They were the same call, and the difference is the whole of the
    /// report: an album dismissed from the mini player went on being offered
    /// back by Home's Continue listening shelf, because `stop()` clears the
    /// *player* and the shelf is drawn from the **saved queue**, which nothing
    /// had been asked to forget. Nothing in the app had ever removed one.
    ///
    /// The order matters. `stop()` reports a durable position on its way out
    /// and that write goes through `AppServices.recordLastPlayed`, so a
    /// dismissal that forgot the queue first would have it written straight
    /// back underneath. Forgetting afterwards is safe, because with `item` nil
    /// there is no snapshot left to save.
    public func dismiss() {
        let kind = item?.kind
        stop()
        if let kind { onDismissed?(kind) }
    }

    public func stop() {
        origin = nil
        reportDurablePosition()
        cancelSleepTimer()
        generation &+= 1
        // And anything still resolving: stopped means stopped, not "until
        // the server answers the last tap" (CC3).
        playRequest &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        chapterTask?.cancel()
        chapterTask = nil
        audibilityCheck?.cancel()
        audibilityCheck = nil
        // Before `removeAllItems`, so the `currentItem` watchdog cannot read a
        // half-torn-down arrangement as a track boundary.
        adoptPlayingPlayerItem(nil)
        queuedPlayerItem = nil
        engine.pause()
        engine.removeAll()
        item = nil
        // After `reportDurablePosition` above, so the position this reports is
        // already recorded by the time anything reacts by flushing it.
        onActiveItemChanged?(nil)
        cursor = nil
        queue.clear()
        preparedNext = nil
        undoableSeek = nil
        status = .idle
        itemTime = 0
        duration = 0
        nowPlaying.clear()
        try? session.deactivate()
        hasActiveSession = false
        sessionEpoch &+= 1
    }

    /// Where a seek came from, which is what decides whether it can be taken
    /// back.
    ///
    /// Size alone cannot decide it. A skip-forward interval goes up to 90
    /// seconds (`ListeningSettings.forwardRange`), so any threshold low enough
    /// to catch a damaging scrub also catches a deliberate skip and buries the
    /// offer to undo under noise.
    public enum SeekOrigin: Sendable {
        /// A scrubber: this app's own, or **the system's** — the Lock Screen,
        /// Control Centre, Notification Centre and the Dynamic Island all draw
        /// one and drive it through `changePlaybackPositionCommand`. That is
        /// the dangerous one, because it can be moved by a gesture aimed at
        /// something else entirely: swiping down for notifications over a
        /// paused episode took a listener from one hour in to nearly finished,
        /// and because a position is pushed to Audiobookshelf as soon as it
        /// changes, the real one was overwritten on the server too.
        case scrubber
        /// A skip button, a chapter jump, a bookmark, restoring a saved
        /// position, or the end of a queue. Deliberate, bounded and trivially
        /// repeatable — nothing here needs taking back.
        case control
    }

    /// A jump big enough, and accidental enough, to be worth being able to
    /// reverse.
    public struct SeekUndo: Equatable, Sendable {
        public let id: MediaID
        /// Where playback was before the jump — what `undoSeek()` returns to.
        public let from: TimeInterval
        public let to: TimeInterval
        public let at: Date

        /// "Jump back to 1:02:14", on both players.
        public var title: String { CoreStrings.text("Jump back to \(Timecode.short(from))") }
        /// The same, with the time spelled out for a screen reader.
        public var accessibilityLabel: String { CoreStrings.text("Jump back to \(Timecode.long(from))") }
        public static var accessibilityHint: String {
            CoreStrings.text("Undoes the last time the position was dragged.")
        }
    }

    /// The last scrubber jump that can still be taken back, or `nil`.
    ///
    /// Kept until the item changes, playback stops, another scrubber jump
    /// replaces it, or it is used — deliberately **not** on a timer, so the
    /// offer is still there when someone opens the app minutes after a lock
    /// screen they never meant to touch.
    public private(set) var undoableSeek: SeekUndo?

    /// The jump to offer back on the player: `undoableSeek`, but only while
    /// the item it was made in is still the one loaded. What both players
    /// show "Jump back to…" from.
    public var offeredSeekUndo: SeekUndo? {
        guard let undo = undoableSeek, item?.id == undo.id else { return nil }
        return undo
    }

    /// Below this a scrub is a nudge, and an undo button for it is clutter.
    /// Above it, a listener has lost their place.
    public static let undoableSeekThreshold: TimeInterval = 30

    /// Puts playback back where it was before the last scrubber jump.
    ///
    /// Reported through the ordinary durable-position path, so the corrected
    /// position reaches the server the same way the accidental one did — which
    /// is the half that matters for a podcast, where the server is the record.
    public func undoSeek() {
        guard let undo = undoableSeek, item?.id == undo.id else {
            undoableSeek = nil
            return
        }
        undoableSeek = nil
        seek(to: undo.from, from: .control)
        PlaybackLog.engine.info(
            "Undid a seek back to \(Int(saturating: undo.from), privacy: .public)s"
        )
    }

    /// Seeks to an absolute position in item time.
    ///
    /// - Parameter origin: see `SeekOrigin`. Defaults to `.control`, so a new
    ///   call site is non-undoable unless it says otherwise — the safe default,
    ///   because a missing undo is a smaller fault than an undo offered for
    ///   every chapter jump.
    /// A scrub from the lock screen, Control Centre or the car: a position
    /// within the window last published there, which for a book with chapters
    /// is the chapter (`PlaybackItem.scrubWindow`). Read back from what was
    /// published rather than worked out again, so a chapter that ends between
    /// the publish and the drag cannot move the scrub into the next one.
    public func seek(toNowPlayingPosition position: TimeInterval) {
        guard let window = publishedScrubWindow else {
            seek(to: position, from: .scrubber)
            return
        }
        seek(to: window.itemTime(at: position), from: .scrubber)
    }

    /// What `updateNowPlaying` last handed the system. See
    /// `seek(toNowPlayingPosition:)`, and `handleTick`, which republishes when
    /// playback leaves it.
    @ObservationIgnored private(set) var publishedScrubWindow: ScrubWindow?

    public func seek(to itemTime: TimeInterval, from origin: SeekOrigin = .control) {
        guard let cursor else { return }

        // Already at the end, and asked to go there: nothing to load.
        if reachedEnd, itemTime >= duration - 0.5 { return }

        // Recorded before the cursor moves, and only for the surface that can
        // be triggered by accident.
        if origin == .scrubber, let id = item?.id {
            let previous = cursor.itemTime
            if abs(itemTime - previous) >= Self.undoableSeekThreshold {
                undoableSeek = SeekUndo(id: id, from: previous, to: itemTime, at: Date())
            }
        }
        moveCursor(cursor, to: itemTime)

        // Moving a cued item is the listener choosing a place: it is kept.
        isOnlyCued = false
        reportDurablePosition()
        updateNowPlaying()
    }

    /// Whether something is loaded and paused, and not on its way anywhere:
    /// listened to here, but not at this moment. What a server may move
    /// (`ProgressCoordinator.takesRemote`); never true of what is playing,
    /// loading or part way through a seek.
    public var isPaused: Bool {
        item != nil && status == .paused && !isPlaying && !isSeeking
    }

    /// Moves a cue, or what is paused, to where the listener has got to
    /// somewhere else.
    ///
    /// **A cue is this phone's guess, made before any server answered**
    /// (§3.108). The app opens, cues the last book at the phone's own record
    /// and only then hears from the server, which may hold a later place from
    /// another device; the pull then left out the loaded item, as it must for
    /// one that is playing, and Play started from the old place and wrote it
    /// back over the newer one.
    ///
    /// **And a book paused here and carried on elsewhere** is the same loss
    /// by a longer road (the developer's decision, 2026-12-26, §3.109). What
    /// is playing is never moved. It reports nothing and starts nothing.
    ///
    /// **What is moved is a cue from then on.** The place is the server's;
    /// nobody has listened from it here. Left as "listened to", it was
    /// reported when the player moved on to something else: an episode
    /// finished on another device was put at its start, a book was chosen,
    /// and zero and "not finished" went to the server over the mark (the
    /// developer's iPhone, 2026-12-26, the first build with this rule).
    /// Playing it or scrubbing it makes it listened to again.
    public func moveCue(to itemTime: TimeInterval) {
        guard isOnlyCued || isPaused, !isPlaying, status != .loading, item != nil, let cursor else { return }
        guard abs(itemTime - cursor.itemTime) >= 1 else { return }
        PlaybackLog.engine.info(
            "\(self.isOnlyCued ? "Cue" : "Paused place", privacy: .public) moved from \(Int(saturating: cursor.itemTime), privacy: .public)s to \(Int(saturating: itemTime), privacy: .public)s: the server has a newer place"
        )
        moveCursor(cursor, to: itemTime)
        isOnlyCued = true
        updateNowPlaying()
    }

    /// Puts the cursor, and the player with it, at a place in the item.
    private func moveCursor(_ current: TimelineCursor, to itemTime: TimeInterval) {
        var cursor = current
        let changedPart = cursor.seek(toItemTime: itemTime)
        self.cursor = cursor
        self.itemTime = cursor.itemTime

        if changedPart || reachedEnd {
            // A different file has to be loaded before the seek means anything,
            // and so does the last one once it has played out.
            loadCurrentPart(seekingTo: cursor.offsetInPart)
            if isPlaying { engine.rate = Float(speed.rawValue) }
        } else {
            isSeeking = true
            // Only the newest seek may end the seeking state. An engine cancels
            // a seek that a later one overtakes and still calls its completion,
            // so two skips in quick succession had the first one's completion
            // clear `isSeeking` while the second was in flight; the next tick
            // then wrote the *old* position back, and the listener saw the
            // skip go backwards before it went forwards (developer, CarPlay,
            // 2026-09-27).
            seekToken &+= 1
            let token = seekToken
            engine.seek(to: cursor.offsetInPart) { [weak self] in
                guard let self, self.seekToken == token else { return }
                self.isSeeking = false
                // Republish once settled, so the lock screen agrees with
                // where playback actually resumed.
                self.updateNowPlaying()
            }
        }
    }

    /// Steps by a number of seconds in item time, so a skip near a file boundary
    /// crosses it rather than stopping at it.
    public func skip(by seconds: TimeInterval) {
        guard let cursor else { return }
        // From the cursor, which a seek moves at once: a second skip made
        // before the first has landed steps on from where the first was
        // going, not from where the player still is.
        seek(to: cursor.itemTime + seconds)
    }

    public func setSpeed(_ speed: PlaybackSpeed) {
        self.speed = speed
        // Every caller is the listener choosing: the speed sheet, the mini
        // player, the car's button and the lock screen's. Remembered for the
        // book or the show it was chosen for (`SpeedMemory`).
        if let item {
            speedMemory?.remember(speed, for: item.id, usual: listening?.defaultSpeed ?? .x1)
        }
        if isPlaying { engine.rate = Float(speed.rawValue) }
        updateNowPlaying()
    }

    /// Jumps to the end and marks the item finished, or back to the start and
    /// marks it unplayed.
    ///
    /// Reported through `onDurablePosition` like any other position, so the
    /// server hears about it through the same path as normal listening.
    public func markFinished(_ finished: Bool) {
        guard item != nil else { return }
        seek(to: finished ? duration : 0)
        if finished { pause() }
    }

    /// Moves the current item onto a different set of sources, keeping the
    /// listener's position.
    ///
    /// Used when a download finishes for whatever is playing: the stream is
    /// replaced by the file on disk without the user doing anything. Reloading
    /// is unavoidable — AVPlayer cannot change an item's URL in place — but a
    /// local file opens fast enough that the seam is not audible, and the
    /// alternative is streaming something already downloaded.
    ///
    /// Does nothing when the part being played has not actually changed source,
    /// so a download completing for a later part of a book causes no
    /// interruption at all.
    public func adoptSources(from timeline: Timeline) {
        guard var cursor, let item else { return }
        guard timeline.parts.count == cursor.timeline.parts.count else { return }

        let current = cursor.partIndex
        let before = cursor.timeline.part(at: current)?.source
        let after = timeline.part(at: current)?.source
        let position = cursor.itemTime
        let wasPlaying = isPlaying

        cursor.replaceTimeline(timeline)
        self.cursor = cursor
        // Memberwise, not field by field — the hand-written version dropped
        // every field added to `PlaybackItem` after it was written.
        var adopted = item
        adopted.timeline = timeline
        self.item = adopted

        // Later parts changing source needs no reload; the new URLs are picked
        // up when the player reaches them.
        guard before != after else {
            PlaybackLog.engine.info("Adopted local sources for later parts")
            return
        }

        loadCurrentPart(seekingTo: cursor.offsetInPart)
        if wasPlaying {
            engine.rate = Float(speed.rawValue)
            status = .playing
            // Swapping the file underneath live playback is the other place a
            // rate is set on something that has just been rebuilt.
            checkAudibility("source swap")
        }
        itemTime = position
        updateNowPlaying()

        PlaybackLog.engine.info(
            "Switched playing item to \(after?.isLocal == true ? "downloaded" : "streamed", privacy: .public) audio"
        )
    }

    /// A server has moved to another of its addresses: what is being played
    /// from it carries on from there, at the same place.
    ///
    /// **A stream names the address it was resolved at**, and the player
    /// holds it: a listener who walks out of the house mid-chapter has a
    /// player buffering from an address that will not answer again until
    /// they come home, and nothing posts a failure for that (§3.99). Nothing
    /// is asked of the server here: its sign-in is in the stream's query and
    /// is the same by either door, so the address alone is exchanged and the
    /// part loaded again where it was.
    ///
    /// What is queued behind was resolved at the old address too, and is
    /// prepared again.
    ///
    /// **Unless the address it left still answers** (`oldStillAnswers`: the
    /// listener came home, and the address for outside works from inside
    /// too). Loading a part again is a moment of silence, and a stream that
    /// is playing has done nothing to deserve one: it is left to finish, and
    /// only what comes after it is moved. A stream that is paused or waiting
    /// is moved either way, since nobody hears that.
    ///
    /// - Parameter move: a stream's address at the server's new one, or `nil`
    ///   for a stream that is not that server's (`ServerRoute.rebased`).
    public func serverMoved(oldStillAnswers: Bool = false, _ move: (URL) -> URL?) {
        guard let cursor else { return }
        let undisturbed = oldStillAnswers && isPlaying && !isStalled ? cursor.partIndex : nil
        let moved = cursor.timeline.rebased(keepingPart: undisturbed, move)
        guard moved != cursor.timeline else { return }
        // Buffering from the address that has gone is still playing, as far
        // as the listener is concerned: they did not pause it.
        let wasWaiting = status == .loading && isStalled
        PlaybackLog.engine.info("The server is at another address; carrying on from it")
        refusalWatch?.cancel()
        adoptSources(from: moved)
        if wasWaiting, status == .loading {
            engine.rate = Float(speed.rawValue)
            status = .playing
            updateNowPlaying()
        }
        if queue.peekNext != nil { schedulePrepareNext() }
    }

    // MARK: - Chapters

    /// Fills in a chapter list for something that started playing without one.
    ///
    /// Same shape as `adoptSources` above: the listener's position is not
    /// touched, nothing reloads, and the only thing that changes is a field
    /// the player was already holding. `PlaybackItem.chapters` is a `var` for
    /// this.
    ///
    /// Guarded on the item's id rather than trusted, because the fetch behind
    /// it is a network round trip and the listener may well have moved on:
    /// stamping one book's chapters onto another is worse than showing none.
    public func adoptChapters(_ chapters: [Chapter], for id: MediaID) {
        guard !chapters.isEmpty, var current = item, current.id == id else { return }
        // Take the fetched list when we had none, or when what we had did not
        // cover the audio and the fetched list does. Never overwrite a good
        // list with a worse one: a stale or still-wrong server answer must not
        // replace chapters that already fit (§3.90).
        let duration = current.resolvedDuration
        let haveUsable = !current.chapters.isEmpty && current.chapters.span(duration)
        guard !haveUsable, chapters.span(duration) || current.chapters.isEmpty else { return }
        current.chapters = chapters
        item = current
        updateNowPlaying()
        onChaptersResolved?(id, chapters)
        PlaybackLog.engine.info(
            "Adopted \(chapters.count, privacy: .public) chapter(s) fetched behind playback"
        )
    }

    private func scheduleChapterEnrichment(for id: MediaID) {
        chapterTask?.cancel()
        chapterTask = Task { [weak self] in await self?.enrichChapters(for: id) }
    }

    /// Asks the server for the metadata the download did not capture.
    ///
    /// Everything about this is best-effort. It cannot fail visibly, it cannot
    /// hold anything up, and on a device with no signal it simply never
    /// answers — which is the whole point of it not being on the path to the
    /// first sound.
    private func enrichChapters(for id: MediaID) async {
        guard let resolveChapters else { return }
        let requested = generation
        guard let chapters = try? await resolveChapters(id) else { return }
        // Re-checked after the one suspension, and it is the only one. The
        // shape §3.28 was written about: a staleness check that stops at the
        // first `await` protects nothing past it.
        guard generation == requested, !Task.isCancelled else { return }
        adoptChapters(chapters, for: id)
    }

    // MARK: - Audibility

    /// How long to give the player before asking whether it really started.
    ///
    /// Long enough that a local file has certainly opened and a streamed one
    /// has had a fair chance at its first buffer, short enough that the answer
    /// is still next to the `Playing …` line it belongs to in the log.
    private static let audibilityGrace = Duration.seconds(2)

    /// Records, a moment after playback was *asked* to start, whether it did.
    ///
    /// **This app has never had a way to tell "playing" from "audible".**
    /// `status = .playing` and the `Playing …` log line are both written on
    /// intent: they say a rate was set on the player, not that a sound came
    /// out. Every failure mode with its own signal — a file that will not open,
    /// one that stops part way, a stream out of buffer — is already observed
    /// and already logged. The one that is left is the one where nothing fails
    /// at all: the session reconfigures, the item loads, the rate is set, the
    /// lock screen shows the right track, and there is silence. A device log of
    /// that is indistinguishable from a device log of success, which is exactly
    /// why a TestFlight report of it could not be told apart from a working run
    /// by reading the log.
    ///
    /// So this asks the player, afterwards, and writes down what it says.
    /// `reasonForWaitingToPlay` is the field that matters —
    /// `automaticallyWaitsToMinimizeStalling` is on, so a rate that was
    /// accepted and then quietly not acted on surfaces there and nowhere else.
    /// The clock is checked too, because `timeControlStatus == .playing` over a
    /// position that has not moved is a different fault from never starting.
    ///
    /// Diagnostic only: it changes no state and takes no recovery action. It
    /// exists to make the next report answerable in one round trip instead of
    /// several.
    /// - Parameter start: where the file's clock is known to be, when the
    ///   engine cannot be asked. At a gapless boundary it still answers for
    ///   the file that has just ended (§3.31), and two seconds into the next
    ///   one that read as a clock which had gone back a whole episode.
    private func checkAudibility(_ context: String, from start: TimeInterval? = nil) {
        audibilityCheck?.cancel()
        lastAudibility = nil
        let requested = generation
        let before = start ?? engine.currentTime ?? .nan
        audibilityCheck = Task { [weak self] in
            try? await Task.sleep(for: Self.audibilityGrace)
            guard !Task.isCancelled else { return }
            self?.reportAudibility(context, generation: requested, from: before)
        }
    }

    private func reportAudibility(_ context: String, generation requested: Int, from before: Double) {
        // Something else has started, or the listener paused: whatever this was
        // scheduled for is no longer the question.
        guard generation == requested, status == .playing else { return }

        let control: String = switch engine.control {
        case .playing: "playing"
        case .paused: "paused"
        case let .waiting(reason): "waiting(\(reason))"
        }

        // The engine's time is unreadable (`nil`, and so NaN here) while there
        // is no current item, which is a real state at the moment this is
        // scheduled. Treating that as "the clock did not move" would cry wolf
        // in exactly the case the log is meant to be trusted in, so an
        // unreadable start reads as zero and only `now` has to be a number.
        let now = engine.currentTime ?? .nan
        let from = before.isFinite ? before : 0
        let advanced = now.isFinite ? now - from : Double.nan

        // **The clock is a second opinion, not the verdict.** A rate that was
        // accepted and never acted on leaves `timeControlStatus` somewhere
        // other than `.playing`, which is the primary signal; the clock catches
        // the rarer shape where the player claims to be playing over a position
        // that is not moving. The threshold is deliberately near zero rather
        // than proportional to the grace period — a file that merely opened
        // slowly is not silent, and calling it silent would bury the real
        // thing.
        //
        // **Stuck is "did not move", not "did not move forward".** A clock
        // that is somewhere else entirely, behind included, was read across a
        // skip back or a change of file, and that is not silence: "SILENT
        // after gapless boundary, clock -3007.55s" was logged as an error at
        // every boundary of a queue that never missed a beat (§3.106).
        let stuck = advanced.isFinite && abs(advanced) <= 0.01
        let audible = engine.control == .playing && !stuck

        let sourceKind = (cursor?.currentPart?.source).map { $0.isLocal ? "local" : "stream" } ?? "none"
        let itemStatus: String
        switch playingPlayerItem?.engineStatus {
        case .none: itemStatus = "no item"
        case .some(.ready): itemStatus = "ready"
        case .some(.failed): itemStatus = "failed"
        case .some(.unknown): itemStatus = "unknown"
        }

        let clock = advanced.isFinite ? String(format: "%+.2f", advanced) : "n/a"
        let detail = """
            \(context): rate \(engine.rate), control \(control), item \(itemStatus), \
            source \(sourceKind), clock \(clock)s, \(session.stateDescription)
            """

        lastAudibility = (context, audible)
        // **The one signal in this class that means sound came out**, rather
        // than that a rate was set. Everything else — `status`, the `Playing …`
        // line, `onActiveItemChanged` — is written on *intent*, and
        // `onActiveItemChanged` in particular fires for a silent cue, which is
        // what the app does to itself at launch. Anything counting how often
        // the listener actually listened has to hang off this, or it is
        // counting launches. See `ReviewPrompt`.
        if audible {
            onAudiblePlayback?()
            PlaybackLog.session.info("Audible after \(detail, privacy: .public)")
        } else {
            PlaybackLog.session.error("SILENT after \(detail, privacy: .public)")
            // Said, and until §3.98 only said: the line above was written
            // seven times that afternoon and nothing acted on it.
            // Or a stream refused while it was paused, which waits instead.
            if !reviveIfPlayerIsDead() { watchForRefusal() }
        }
    }

    /// Finds out whether a stream that stopped arriving is late or refused.
    ///
    /// **`AVPlayer` does not say** (measured 2026-12-25, `PlaybackFailureTests`):
    /// a server that answers 401 part way through a file is a stall to it, and
    /// it waits for ever. No failure is posted, so nothing that recovers from
    /// one ran, and a book whose one-hour token had run out sat buffering
    /// (§3.99). The server is asked about the very URL being played, and only
    /// a refusal is acted on: signing afresh loads the stream again, which on
    /// a connection that is merely slow would throw away what had arrived.
    private func watchForRefusal() {
        guard let isStreamRefused, let source = cursor?.currentPart?.source, case let .remote(url) = source else { return }
        refusalWatch?.cancel()
        let requested = generation
        let checks = refusalChecks
        refusalWatch = Task { [weak self] in
            for wait in checks {
                try? await Task.sleep(for: wait)
                guard let self, self.isWaiting(for: source, since: requested) else { return }
                guard await isStreamRefused(url) else { continue }
                guard self.isWaiting(for: source, since: requested) else { return }
                PlaybackLog.engine.error("The server refuses the stream being played; signing it afresh")
                // Playing is what was asked for, and is what the new stream
                // carries on with.
                self.isStalled = false
                self.status = .playing
                self.handleFailure(reason: "the server refused the stream")
                return
            }
        }
    }

    /// Whether the listener is still waiting on this stream: not paused, not
    /// moved on, and nothing coming out.
    private func isWaiting(for source: SourceRef, since requested: Int) -> Bool {
        guard !Task.isCancelled, generation == requested, cursor?.currentPart?.source == source else { return false }
        if status == .loading { return isStalled }
        guard status == .playing else { return false }
        if case .waiting = engine.control { return true }
        return false
    }

    // MARK: - Sleep timer

    /// Starts a sleep timer, replacing any running one.
    ///
    /// End-of-chapter is the option that matters for audiobooks: falling asleep
    /// mid-sentence and having to hunt back for your place is exactly what a
    /// timer is meant to prevent.
    public func startSleepTimer(_ timer: SleepTimer) {
        cancelSleepTimer()
        sleepTimer = timer

        switch timer {
        case let .minutes(minutes):
            startSleepCountdown(seconds: TimeInterval(minutes) * 60)

        case .endOfEpisode:
            // Watched rather than scheduled: a chapter's end moves when the user
            // seeks, so a fixed deadline would fire in the wrong place.
            sleepRemaining = nil
            sleepTask = Task { [weak self] in
                while !Task.isCancelled {
                    // Finer steps while fading, so the volume falls rather
                    // than steps.
                    let fading = self?.secondsToSleepBoundary.map { $0 <= SleepFade.duration + 1 } ?? false
                    try? await Task.sleep(for: fading ? Self.sleepFadeStep : .seconds(1))
                    // **The `self` check returns; only the boundary check
                    // continues.** Both used to `continue`, so a controller
                    // that had gone away left this waking every second for the
                    // life of the process. A missing boundary is temporary and
                    // worth waiting through; a missing controller never comes
                    // back.
                    guard !Task.isCancelled, let self else { return }
                    guard let left = secondsToSleepBoundary else { continue }
                    if left <= 0.5 {
                        finishSleep()
                        return
                    }
                    setSleepVolume(SleepFade.volume(remaining: left))
                }
            }
        }
    }

    /// How often the fade moves the volume.
    private static let sleepFadeStep: Duration = .milliseconds(200)

    /// The countdown, by the clock rather than by counting ticks, so the fade
    /// can step finely without the countdown drifting. `startSleepTimer`'s
    /// minutes, or a test's seconds.
    func startSleepCountdown(seconds: TimeInterval) {
        let end = ContinuousClock.now + .seconds(seconds)
        sleepRemaining = seconds
        sleepTask = Task { [weak self] in
            while true {
                let left = Self.seconds(in: end - ContinuousClock.now)
                guard left > 0 else { break }
                try? await Task.sleep(for: left <= SleepFade.duration + 1 ? Self.sleepFadeStep : .seconds(1))
                guard !Task.isCancelled, let self else { return }
                let now = max(0, Self.seconds(in: end - ContinuousClock.now))
                sleepRemaining = now.rounded(.up)
                setSleepVolume(SleepFade.volume(remaining: now))
            }
            guard !Task.isCancelled, let self else { return }
            finishSleep()
        }
    }

    private static func seconds(in duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    /// Where end-of-chapter sleep should stop: the current chapter's end, or the
    /// end of the item when there are no chapters (`SleepTimer.stop(for:)`).
    private var sleepBoundary: TimeInterval? {
        item?.chapter(at: itemTime)?.end ?? duration
    }

    /// Seconds heard until `sleepBoundary`, at the speed playing.
    private var secondsToSleepBoundary: TimeInterval? {
        guard let boundary = sleepBoundary else { return nil }
        return (boundary - itemTime) / max(speed.rawValue, 0.1)
    }

    /// The sleep fade's share of the player's volume. Full is always the
    /// right thing to put back.
    private func setSleepVolume(_ volume: Float) {
        sleepVolume = volume
        // By the task, not by `sleepTimer`: a countdown is running whichever
        // way it was started.
        let fading = volume < 1 && sleepTask != nil
        if isSleepFading != fading { isSleepFading = fading }
        applyVolume()
    }

    /// **The one place the player's volume is set.** Two things want it, the
    /// sleep fade and volume levelling (1.3 F8), and the engine has one
    /// number: either writing it directly would undo the other, a fade that
    /// ended by putting a levelled track back to full, or a track change in
    /// the last thirty seconds that cancelled the fade.
    private func applyVolume() {
        let volume = sleepVolume * levelVolume
        if engine.volume != volume { engine.volume = volume }
    }

    /// Works out volume levelling's share again (1.3 F8): for a new item, a
    /// new origin, a shuffle, or the setting changing under the track playing.
    public func refreshLevelVolume() {
        let level = VolumeLevelling.volume(
            for: item,
            mode: listening?.volumeLevelling ?? .off,
            wholeAlbum: origin?.role == .album && !queue.isShuffled
        )
        guard level != levelVolume else { return }
        levelVolume = level
        applyVolume()
    }

    /// Gives a listener who is still awake more time (1.3 F5): what a shake
    /// of the phone does. **Only while the timer is fading**, which is when
    /// someone awake notices it is about to stop, and which keeps a phone
    /// carried in a pocket from adding ten minutes every few steps.
    ///
    /// The volume comes back at once and the timer becomes a countdown of
    /// whatever was left plus `seconds`. End of chapter becomes a countdown
    /// too: its chapter is the one that was just about to end. False when
    /// there was nothing to extend.
    @discardableResult
    public func extendSleepTimer(by seconds: TimeInterval = SleepFade.shakeExtension) -> Bool {
        guard sleepTask != nil, isSleepFading, seconds > 0 else { return false }
        let left = sleepRemaining ?? 0
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = .minutes(max(1, Int((seconds / 60).rounded())))
        setSleepVolume(1)
        startSleepCountdown(seconds: left + seconds)
        PlaybackLog.engine.info("Sleep timer extended")
        return true
    }

    /// Ends the timer, and puts the volume back wherever the fade had it:
    /// turned off, replaced, stopped or finished, or the next play would be
    /// silent.
    public func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = nil
        sleepRemaining = nil
        setSleepVolume(1)
    }

    private func finishSleep() {
        // Back before pausing, not after: `pause()` records the position
        // that is saved and sent to the server, and that should be the one
        // the listener last heard, whichever way they resume.
        if let item, item.kind.resumesPosition, isPlaying, !item.isMissingAudio, sleepTimer == .endOfEpisode,
           duration > 0, duration - itemTime <= 1.5 * max(speed.rawValue, 1) {
            finishAtSleep(item)
        } else if let item, let back = SleepFade.resumePoint(stoppedAt: itemTime, wasPlaying: isPlaying, kind: item.kind) {
            seek(to: back)
        }
        if !reachedEnd { pause() }
        cancelSleepTimer()
        PlaybackLog.engine.info("Sleep timer stopped playback")
    }

    // MARK: - Chapters

    public func skipToNextChapter() {
        guard let item, let next = item.chapter(after: itemTime) else { return }
        seek(to: next.start)
    }

    public func skipToPreviousChapter() {
        guard let item, let previous = item.chapter(before: itemTime) else { return }
        seek(to: previous.start)
    }

    // MARK: - Observation

    /// Interruptions and route changes, through the session port: on Apple
    /// platforms `AVAudioSession`'s notifications, observed by
    /// `AudioSessionControlling.observeEvents`.
    private func observeSession() {
        sessionEvents = session.observeEvents { [weak self] event in
            guard let self else { return }
            switch event {
            case .interruptionBegan:
                handleInterruptionBegan()
            case let .interruptionEnded(shouldResume):
                handleInterruptionEnded(shouldResume: shouldResume)
            case let .routeChanged(deviceLost):
                readOutputRoute()
                // No car on the route any more: the next one starts afresh.
                // From what was just read: asking the session again was a
                // second trip to the audio server on the main thread for
                // the answer already in hand (FI3).
                if phoneSetsVolume { lastCarUse = nil }
                if deviceLost { handleRouteLost() }
            case .mediaServicesReset:
                handleMediaServicesReset()
            }
        }
        readOutputRoute()
    }

    private func readOutputRoute() {
        let sets = session.phoneSetsVolume
        if sets != phoneSetsVolume { phoneSetsVolume = sets }
        let name = session.outputName
        if name != outputName { outputName = name }
    }

    /// The output disappeared under us. Pausing (rather than leaving `status`
    /// to drift from what is actually audible) is what every well-behaved
    /// media app does when headphones are unplugged or a car goes out of
    /// range, and it is what keeps `AutoResume` truthful the next time a car
    /// route appears.
    private func handleRouteLost() {
        guard isPlaying else { return }
        pause()
        PlaybackLog.session.info("Route lost, paused")
    }

    /// The audio service restarted under us (§3.91, §3.98).
    ///
    /// **The player is made again, not reloaded.** §3.91 loaded the current
    /// part again into the same player, and a player does not outlive the
    /// service that made it: it took the file and the rate, reported nothing,
    /// and never played again. On 2026-11-17 that was every play for an
    /// afternoon, the book and a downloaded playlist alike, each logged
    /// `SILENT … item unknown` until the app was closed. The test of §3.91
    /// passed throughout, because its engine was a fake that cannot die.
    ///
    /// Reached three ways, and all three are needed: the session's reset
    /// notification; the item the player held failing with "media services
    /// were reset" (`engineLostMediaServices`), which on that day arrived
    /// three hours before the notification did; and a play that the player
    /// simply did not take (`reviveIfPlayerIsDead`).
    ///
    /// With nothing loaded the player is made again all the same: the next
    /// thing played would otherwise go into the dead one.
    private func handleMediaServicesReset(reason: String = "Media services were reset") {
        // One restart is announced once per session object and once more by
        // the item: three notifications in 23 ms on the day. One rebuild.
        let now = Date()
        if let last = lastPlayerRebuild, now.timeIntervalSince(last) < Self.rebuildCoalescing { return }
        lastPlayerRebuild = now

        hasActiveSession = false
        sessionEpoch &+= 1
        isActivatingSession = false
        engine.rebuild()
        guard item != nil, let cursor else {
            PlaybackLog.session.error("\(reason, privacy: .public); made the player again, with nothing loaded")
            return
        }
        let wasPlaying = isPlaying || status == .loading
        PlaybackLog.session.error(
            "\(reason, privacy: .public); made the player again and loaded the current part"
        )
        loadCurrentPart(seekingTo: cursor.offsetInPart)
        status = .paused
        updateNowPlaying()
        schedulePrepareNext()
        if wasPlaying { resume() }
    }

    /// A play the player did not take is a dead player, and is answered with
    /// a new one, once.
    ///
    /// The shape in the log of 2026-11-17, seven times: asked to play, and two
    /// seconds on the rate is 0, the player says it is paused, not waiting,
    /// and the item has never opened. A stream on a bad connection does not
    /// look like this: the player *waits* for it, and says so. Neither does a
    /// file that will not open: that fails, and is handled as a failure.
    ///
    /// Once for each thing played, so a player that is dead for a reason a new
    /// one does not cure cannot loop.
    private func reviveIfPlayerIsDead() -> Bool {
        guard engine.control == .paused,
              playingPlayerItem?.engineStatus == .unknown,
              revivedGeneration != generation
        else { return false }
        revivedGeneration = generation
        lastPlayerRebuild = nil
        handleMediaServicesReset(reason: "The player did not take a play")
        return true
    }

    private func handleInterruptionBegan() {
        // **The session is no longer ours, whatever was playing.** An
        // interruption deactivates it, and one that ends without permission
        // to resume (or began while this was paused) never hands it back.
        // `hasActiveSession` went on saying it was held, so the next
        // `resume()` set a rate on a session nobody had activated: from the
        // background, where only a held session may sound, that is a play
        // command that does nothing. Cleared here, `resume()` takes it again.
        hasActiveSession = false
        sessionEpoch &+= 1
        wasPlayingBeforeInterruption = isPlaying
        guard isPlaying else { return }
        pause()
        PlaybackLog.session.info("Interrupted, paused")
    }

    /// - Parameter shouldResume: the system's own opinion, carried on
    ///   `AVAudioSessionInterruptionOptionKey`. Only acted on when this
    ///   controller was actually sounding when the interruption began —
    ///   otherwise a call ending would resume something the listener had
    ///   already paused themselves before the phone ever rang.
    private func handleInterruptionEnded(shouldResume: Bool) {
        defer { wasPlayingBeforeInterruption = false }
        guard wasPlayingBeforeInterruption, shouldResume else { return }
        // Reactivated off the main thread, then resumed only if nothing else
        // happened meanwhile: the listener may have pressed play or pause
        // themselves, or started something else, in the moment it took.
        let requested = generation
        let spoken = item?.kind.isSpokenWord ?? false
        Task { [weak self] in
            guard let self else { return }
            // Through `activateSession`, so the flag `resume()` reads says
            // what this just did.
            await self.activateSession(forSpokenWord: spoken)
            guard self.generation == requested, self.status == .paused else { return }
            self.resume()
            PlaybackLog.session.info("Interruption ended, resumed")
        }
    }

    /// Takes ownership of the file the player is playing, and watches it.
    ///
    /// Every assignment to `playingPlayerItem` goes through here so the
    /// engine's watch can never outlive the item it describes. It previously
    /// did not exist at all, which is why the most common failure — a file that
    /// will not open — was silent: `failedToPlayToEndTime` is posted when
    /// playback *stops*, and a file that never started never posts it. The only
    /// signal is the item's status (`AudioEngine.watch`).
    private func adoptPlayingPlayerItem(_ playerItem: (any AudioEngineItem)?) {
        isStalled = false
        playingPlayerItem = playerItem
        engine.watch(playerItem)
    }

    /// The current part will not play.
    ///
    /// Recovery, not just reporting. A downloaded part carries the stream it
    /// replaced as its `fallback`, and a downloaded file is not guaranteed
    /// playable — the stream was transcoded to something this device asked for
    /// and the download is whatever the server happened to hold, so a FLAC
    /// library produces files that open on one device and not on another.
    /// Reporting alone left the listener with a dead play button and the audio
    /// one request away.
    ///
    /// The part is also reported unplayable, so whatever owns that file stops
    /// offering it — without that, the next `localise` swaps the broken file
    /// straight back in underneath us.
    func handleFailure(reason: String) {
        guard let cursor, let item else {
            status = .failed(CoreStrings.text("This file couldn't be played."))
            return
        }
        let partIndex = cursor.partIndex

        // **A stream may only have outlived the credential in its URL.** Asked
        // before anything is given up on, and again at each expiry (see
        // `renewedPart`): a server with nothing to renew answers `nil` and the
        // failure carries on below exactly as it always did.
        let wasJustRenewed = renewedPart.map {
            $0.id == item.id && $0.index == partIndex && Date().timeIntervalSince($0.at) < renewalInterval
        } ?? false
        if let refreshStreams,
           item.timeline.part(at: partIndex)?.source.isLocal == false,
           !wasJustRenewed {
            renewedPart = (item.id, partIndex, Date())
            let requested = generation
            Task { [weak self] in
                let timeline: Timeline?
                do {
                    timeline = try await refreshStreams(item)
                } catch {
                    guard let self, self.generation == requested, self.item?.id == item.id else { return }
                    self.renewalFailed(error, for: item, partIndex: partIndex, reason: reason)
                    return
                }
                guard let self, self.generation == requested, self.item?.id == item.id else { return }
                if let timeline,
                   timeline.parts.count == item.timeline.parts.count,
                   timeline.part(at: partIndex)?.source != item.timeline.part(at: partIndex)?.source {
                    PlaybackLog.engine.info(
                        "Part \(partIndex, privacy: .public)'s stream was signed afresh; carrying on where it stopped"
                    )
                    self.adoptSources(from: timeline)
                } else {
                    self.handleFailure(reason: reason)
                }
            }
            return
        }

        guard let recovered = item.timeline.fallingBack(atIndex: partIndex) else {
            // **Which source failed is the whole diagnosis, and the line did not
            // say.** "Nothing to fall back to" has two very different meanings: a
            // *stream* that would not open (the server refused, or the network
            // was saturated by something else this app is doing), or a *local
            // file* that would not open (a download that installed an error page,
            // a file deleted underneath a queue). A device log showing this while
            // sixty downloads ran could not distinguish them, and they want
            // opposite fixes. The path is safe to log; the query string, which
            // carries auth, is not.
            let source = item.timeline.part(at: partIndex)?.source
            let kind = source.map { $0.isLocal ? "local file" : "stream" } ?? "unknown source"
            PlaybackLog.engine.error(
                """
                Playback failed on part \(partIndex, privacy: .public) \
                (\(kind, privacy: .public) \(source?.url.lastPathComponent ?? "?", privacy: .public)), \
                nothing to fall back to: \(reason, privacy: .public)
                """
            )

            // A file that only this device claims is fine has to stop being
            // offered, or every replay walks into the same wall. Until now only
            // the branch below — the one that had somewhere to fall back to —
            // said so, and this one, the dead end, said nothing.
            if source?.isLocal == true {
                onPartUnplayable?(item.id, partIndex)
            }

            // **Something that was playing and then could not continue is not
            // something that would not play.**
            //
            // Both arrive here, and they want opposite answers. A source that
            // never opened is worth stopping on and saying so: a server that is
            // down would otherwise rip through a forty-track album in seconds,
            // failing on each. But audio that *was* playing and ran out leaves
            // the listener staring at a track with time still on the clock and
            // nothing happening — reported as an album that "gets to the end of
            // the track but won't move forward, saying there's still another
            // minute left on it".
            //
            // Three ways to have had a real chance, because the failures this
            // covers reach here in different states:
            //
            // - **The file opened.** A download cut short keeps its container
            //   header, so it declares the full length and reaches
            //   `.readyToPlay` — then `AVPlayer` posts `failedToPlayToEndTime`
            //   ("Invalid sample cursor") the moment it reads past the audio,
            //   which can be within a second of the track starting. Nothing is
            //   coming; the rest of that file does not exist.
            // - **The position had moved**, so something was audible before it
            //   gave out, whatever state the player is in now.
            // - **This part has already been recovered once.** A downloaded
            //   part that runs out falls back to the stream it replaced, and on
            //   a phone with no signal — the walk this was reported from — that
            //   stream will not open either. The second failure looks exactly
            //   like a source that never worked: a `.failed` item, no fallback
            //   left, and, when the file gave out early enough, a cursor still
            //   at zero. The difference is only that we already know this
            //   part's own file was broken, so this is a second attempt, not a
            //   first. Without it the album stopped dead on a broken track,
            //   which is the whole of the report.
            let alreadyRecovered = recoveredPart?.id == item.id && recoveredPart?.index == partIndex
            let hadRealChance = playingPlayerItem?.engineStatus == .ready
                || cursor.offsetInPart > 0
                || alreadyRecovered
            if hadRealChance {
                continuePast(unplayablePart: cursor)
                return
            }

            // A stream that never opened is the server not being reached,
            // and is said as that: "This file couldn't be played" over a
            // book whose next part was simply not downloaded, in a tunnel,
            // blamed the file (§3.91).
            status = .failed(
                source?.isLocal == false
                    ? CoreStrings.text("Couldn't reach your server to play this.")
                    : CoreStrings.text("This file couldn't be played.")
            )
            return
        }

        PlaybackLog.engine.error(
            "Part \(partIndex, privacy: .public) wouldn't play (\(reason, privacy: .public)); falling back to its other source"
        )
        onPartUnplayable?(item.id, partIndex)
        recoveredPart = (item.id, partIndex)
        // Reuses the download-completed path, which already reloads the current
        // part at the listener's position and keeps the transport state.
        adoptSources(from: recovered)
    }

    /// The server was asked to sign a stream again and would not, or did not
    /// answer.
    ///
    /// A refused sign-in stops here and says so. So does a book or an episode
    /// whose server went away: going on to the next part, as below, would
    /// skip hours of it for want of a signal. An album does move on, and so
    /// does a part whose own download has already been found broken.
    private func renewalFailed(_ error: any Error, for item: PlaybackItem, partIndex: Int, reason: String) {
        let isRefused = (error as? ServerError)?.isAuthenticationFailure == true
        let wasRecovered = recoveredPart?.id == item.id && recoveredPart?.index == partIndex
        guard isRefused || (item.kind.isSpokenWord && !wasRecovered) else {
            handleFailure(reason: reason)
            return
        }
        PlaybackLog.engine.error(
            "Part \(partIndex, privacy: .public)'s stream could not be signed afresh: \(LogSafe.describe(error), privacy: .public)"
        )
        engine.pause()
        reportDurablePosition()
        fail(error, title: item.title, kind: item.kind)
    }

    /// Carries on from a part whose audio ran out before its stated end.
    ///
    /// Deliberately **not** `handlePartEnded`. That function reads
    /// `queuedPlayerItem` and hands it to `adopt` as the file the player has
    /// already rolled on to — true at a real boundary, false here: the player
    /// is still sitting on the item that failed, so adopting the queued one
    /// would report the next track as playing while nothing was. The queued
    /// file is dropped and the next thing is loaded from the start instead,
    /// which costs the gapless transition on a track that was already broken.
    ///
    /// The position reached is reported first, because it is the last honest
    /// thing known about where the listener got to and `next()` does not
    /// report one — a skip is not a play.
    private func continuePast(unplayablePart cursor: TimelineCursor) {
        var cursor = cursor
        let wasPlaying = isPlaying
        reportDurablePosition()
        // Stops the clock running on silently. The player keeps its rate after
        // a failed item, so the scrubber would otherwise crawl on across audio
        // that is not there.
        engine.pause()

        // Another file in the same item — an audiobook whose fourth part is the
        // short one. The book carries on from the fifth.
        if cursor.advanceToNextPart() {
            self.cursor = cursor
            itemTime = cursor.itemTime
            loadCurrentPart(seekingTo: 0)
            if wasPlaying {
                engine.rate = Float(speed.rawValue)
                status = .playing
            }
            updateNowPlaying()
            schedulePrepareNext()
            return
        }

        guard queue.peekNext != nil else {
            // Nothing to move on *to*, so there is nothing to be gained by
            // hiding it. Reporting the failure is the only way the listener
            // learns the file is broken — and dressing a dead end up as a
            // finished track would take that away, which is what the "a stream
            // that will not play either is a genuine failure and has to be
            // said" rule already settled.
            status = .failed(CoreStrings.text("This file couldn't be played."))
            updateNowPlaying()
            return
        }

        PlaybackLog.engine.info("Nothing left to play this part from; moving to the next queue entry")
        Task { await next() }
    }

    /// The stream has run out of buffer.
    ///
    /// Reported as loading rather than left alone: a stall is invisible, and an
    /// invisible stall is a play button that looks broken. Tapping it pauses
    /// audio that was about to resume, which is how a slow server turns into a
    /// bug report about the play button.
    private func handleStall() {
        guard status == .playing else { return }
        isStalled = true
        status = .loading
        // **The lock screen has to be told, or it goes on playing without us.**
        //
        // `MPNowPlayingInfoCenter` does not poll: it takes the last position it
        // was given and *extrapolates* from it at whatever rate it was last
        // told. Leaving that rate at 1× through a stall means the lock screen
        // and CarPlay keep animating a scrubber forward across audio that is
        // not arriving — reported as "when it's buffering the UI still shows
        // the playback continuing". The in-app scrubber does not drift, because
        // it reads the player's own clock, which is exactly why the two
        // disagreed. `handleBufferRecovered` has always published on the way
        // out; this is the matching call on the way in.
        updateNowPlaying()
        PlaybackLog.engine.info("Playback stalled; waiting for buffer")
        watchForRefusal()
    }

    private func handleBufferRecovered() {
        guard isStalled else { return }
        isStalled = false
        // Only if nothing else has happened in the meantime — the listener may
        // have paused, or moved on entirely, while the buffer was filling.
        guard status == .loading else { return }
        status = .playing
        updateNowPlaying()
    }

    private func handleTick(_ seconds: TimeInterval) {
        // Ignore positions observed mid-seek: they describe where playback was,
        // not where it is going, and applying one undoes the seek on screen.
        guard !isSeeking else { return }
        // Nor one that arrives after the end: pausing there sends a last one.
        guard !reachedEnd else { return }
        guard var cursor else { return }
        cursor.update(offsetInPart: seconds)
        self.cursor = cursor
        itemTime = cursor.itemTime
        // **A chapter ending is a transition the system cannot see.** The lock
        // screen and the car are handed a chapter and extrapolate from it, so
        // without this they ran past its end, one title behind the audio.
        if let window = publishedScrubWindow, let item, item.chapter(at: itemTime) != window.chapter {
            updateNowPlaying()
        }
    }

    /// Reads the player's own position into the cursor.
    ///
    /// The periodic observer is the normal source, but it does not fire while
    /// paused and can lag a seek, so anything that publishes to the lock screen
    /// asks the player directly first.
    private func syncItemTimeFromPlayer() {
        // **Nor until a seek has landed**, as `handleTick` does not. A book
        // starts at zero and seeks to its place; a pause in between read the
        // zero, and reported it to the server as the listener's place (§3.103).
        guard !reachedEnd, !isSeeking, var cursor, let current = engine.currentTime else { return }
        cursor.update(offsetInPart: current)
        self.cursor = cursor
        itemTime = cursor.itemTime
    }

    /// The engine moves on to the next thing in its own queue at the
    /// boundary, so state is moved to match rather than reloading — reloading
    /// would re-buffer audio that is already playing and cause an audible gap.
    ///
    /// What it moved *on to* is `queuedPlayerItem`, held since the moment this
    /// controller inserted it, and **not** `engine.currentItem`. Whether the
    /// player has swapped `currentItem` by the time this runs is nowhere
    /// guaranteed, and reading it here is what froze the screen a track behind
    /// the audio — see `queuedPlayerItem`.
    private func handlePartEnded() {
        guard var cursor else { return }
        // **The file that ended is followed by one that is not here** (§3.91):
        // a hole in a part-downloaded book, or its missing end. Decided before
        // anything is adopted or reported, because this is neither a boundary
        // to roll across nor the end of the item.
        if let item, item.isMissingAudio {
            let endsAtHole = cursor.timeline.part(after: cursor.partIndex) != nil
                && cursor.timeline.contiguousPart(after: cursor.partIndex) == nil
            let endsShort = cursor.timeline.part(after: cursor.partIndex) == nil
                && cursor.timeline.duration < duration - Timeline.seamTolerance
            if endsAtHole || endsShort {
                handleMissingAudio()
                return
            }
        }

        let started = queuedPlayerItem
        queuedPlayerItem = nil

        // More files in the same item: an audiobook crossing a file boundary.
        if cursor.advanceToNextPart() {
            self.cursor = cursor
            itemTime = cursor.itemTime
            adoptPlayingPlayerItem(started ?? engine.currentItem)

            if let following = cursor.timeline.contiguousPart(after: cursor.partIndex) {
                queuedPlayerItem = insert(url: following.source.url)
            } else {
                insertPreparedNextIfReady()
            }
            updateNowPlaying()
            return
        }

        // The end, whatever the last tick said.
        cursor.update(offsetInPart: .greatestFiniteMagnitude)
        self.cursor = cursor
        reportDurablePosition()

        // Reached the end of the last part, so the item is genuinely finished —
        // as opposed to skipped, which comes through `next()` and is not a play.
        if let finished = item?.id {
            onItemCompleted?(finished)
        }

        // The item finished. If its successor was pre-inserted, the player is
        // already playing it, so adopt it in place rather than reloading.
        if let started, let nextItem = preparedNext, queue.advance() != nil {
            adopt(nextItem, playing: started, startAt: preparedNextStart)
            return
        }

        // Nothing was queued ahead — either preparation failed or the next item
        // arrived late. Load it the slow way rather than stopping.
        if queue.peekNext != nil {
            Task { await next() }
            return
        }

        // Genuinely the end. **Stop the player, not just the label.** Setting
        // `status` alone left anything still sitting in the engine's queue
        // sounding under a UI that said playback had finished.
        settleAtEnd()
    }

    private func settleAtEnd() {
        engine.pause()
        reachedEnd = true
        itemTime = duration
        status = .paused
        updateNowPlaying()
    }

    /// End of chapter, on the last chapter, or End of episode: the book is
    /// over, and is left finished.
    ///
    /// **It was wound back thirty seconds like any other sleep** (§3.100),
    /// half a second before its end: never finished, on this phone or the
    /// server, and the next play repeated the ending.
    private func finishAtSleep(_ item: PlaybackItem) {
        guard var cursor else { return }
        cursor.update(offsetInPart: .greatestFiniteMagnitude)
        self.cursor = cursor
        reportDurablePosition()
        onItemCompleted?(item.id)
        settleAtEnd()
    }

    /// The player moved on without this controller being the one that moved it.
    ///
    /// A safety net under the end-of-item notification, not a replacement for
    /// it. The notification is a single point of failure for the one thing a
    /// listener cannot miss — audio carrying on while the screen, the lock
    /// screen and CarPlay all sit on the previous track — and it has now failed
    /// once in the field. `currentItem` changing to the file this controller
    /// queued is the same event observed a second way, so whichever arrives
    /// first does the work and the other finds nothing left to do:
    /// `handlePartEnded` clears `queuedPlayerItem` and moves `playingPlayerItem`
    /// on, which is exactly what both of these guards test.
    private func reconcileCurrentItem() {
        guard let current = engine.currentItem,
              let outgoing = playingPlayerItem,
              current !== outgoing,
              current === queuedPlayerItem
        else { return }

        // **A file the player discarded is not a file that finished.**
        //
        // A queue player drops an item that will not load and moves to the
        // next one by itself — the same observable change as a track boundary,
        // with the opposite meaning. Taking it for a boundary scrobbles a track
        // that never played a frame, skips silently past it, and hands the
        // listener the *following* track as though nothing went wrong.
        // `handleFailure` owns that path and can fall back to another source
        // for it; this must not race it.
        //
        // Two checks rather than one, because they fail at different moments:
        // `status` may not have flipped to `.failed` by the time the queue has
        // already moved on, but an item that never played has a `currentTime`
        // of zero either way. A genuine end is always somewhere past zero.
        guard outgoing.engineStatus != .failed else { return }
        guard let played = outgoing.playedSeconds, played > 0 else { return }

        PlaybackLog.engine.info("Player advanced without an end-of-item notification; catching up")
        handlePartEnded()
    }

    /// Takes over an item the player has already started, without touching the
    /// player's queue.
    ///
    /// - Parameter playing: the file the engine has rolled on to —
    ///   passed in rather than read back from `engine.currentItem`, because the
    ///   player's answer at this moment is a race this code lost in the field.
    ///   See `queuedPlayerItem`.
    private func adopt(_ item: PlaybackItem, playing: any AudioEngineItem, startAt start: TimeInterval) {
        generation &+= 1
        adoptPlayingPlayerItem(playing)
        undoableSeek = nil
        recoveredPart = nil
        renewedPart = nil
        self.item = item
        onActiveItemChanged?(item.id)
        duration = item.resolvedDuration
        // Rolled into without a gap: the next book or show starts at the
        // speed chosen for it, and anything else carries on as this was.
        let before = speed
        speed = item.defaultSpeed ?? speedMemory?.speed(for: item.id) ?? speed
        if speed != before { engine.rate = Float(speed.rawValue) }
        cursor = TimelineCursor(timeline: item.timeline)
        itemTime = 0
        status = .playing
        preparedNext = nil
        preparedNextStart = 0
        configureRemoteCommands(for: item.kind)

        // A track always begins at zero and this does nothing. A book or a
        // podcast that was part-way through does not: the file is already
        // playing from its start, so the position has to be applied now. Without
        // it, rolling into a half-finished book restarted it — and the next
        // durable report wrote that zero back to the server.
        if start > 1 {
            seek(to: start)
        }

        updateNowPlaying()
        schedulePrepareNext()

        PlaybackLog.engine.info(
            "Advanced to next queue entry at \(Int(saturating: start), privacy: .public)s, \(item.timeline.parts.count, privacy: .public) part(s)"
        )
        // No rate is set here — the player is already rolling — so this asks a
        // slightly different question: did the gapless boundary keep sounding?
        // The new file began at zero whatever the engine still says, and a
        // part-heard one has been sent on to its place, which is movement too.
        checkAudibility("gapless boundary", from: 0)
    }

    /// Called whenever this controller republishes what is playing.
    ///
    /// **Multi-subscriber from the outset, deliberately.** Every hook on this
    /// class that started as a single slot has since had to grow one —
    /// `onActiveItemChanged` was claimed by `AppServices` for progress sync, so
    /// CarPlay could not be told what the phone had done and got
    /// `AppServices.observePlayback` bolted on beside it; `onSourcesChanged` is
    /// in the same position today. A stored closure that only one caller can
    /// hold is a bug with a delay on it.
    ///
    /// The set of moments this fires on is exactly the set
    /// `updateNowPlaying()` runs for: play, pause, seek, skip, speed change,
    /// stall, track boundary, and a queue entry being adopted. It is **not** on
    /// the 0.2-second UI tick, so this is a transition feed rather than a
    /// clock — anything that needs the elapsed time between transitions should
    /// extrapolate from the last one, which is what
    /// `WatchNowPlayingPayload.extrapolatedItemTime` does and what
    /// `MPNowPlayingInfoCenter` has always done.
    @discardableResult
    public func observeNowPlaying(_ body: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        nowPlayingObservers[token] = body
        return token
    }

    public func removeNowPlayingObserver(_ token: UUID) {
        nowPlayingObservers.removeValue(forKey: token)
    }

    @ObservationIgnored
    private var nowPlayingObservers: [UUID: @MainActor () -> Void] = [:]

    /// Test seam — see `WatchPushTests`.
    var nowPlayingObserverCount: Int { nowPlayingObservers.count }

    private func reportDurablePosition() {
        guard let item, let cursor else { return }
        // Nothing has been listened to, so there is no place to report. Every
        // caller comes through here: the periodic tick, which fires as a cued
        // item loads, and pausing or putting away something never played.
        guard !isOnlyCued else { return }
        onDurablePosition?(item.id, cursor.itemTime, duration)
    }

    /// Hands Now Playing over again, cover included, for a screen that has
    /// only just appeared: a car connecting to a phone already playing.
    ///
    /// Everything the car shows was published when it changed, which for a
    /// track started on the phone was before the car existed. See
    /// `NowPlayingPresenter.republishArtwork()`.
    public func republishNowPlaying() {
        nowPlaying.republishArtwork()
        updateNowPlaying()
    }

    private func updateNowPlaying(caller: String = #function, file: String = #fileID, line: Int = #line) {
        NowPlayingTrace.note("updateNowPlaying from \(NowPlayingTrace.site(caller, file, line)): item \(item?.id.description ?? "none"), playing \(isPlaying), status \(String(describing: status)), time \(Int(itemTime))s, observers \(nowPlayingObservers.count)")
        guard let item else {
            publishedScrubWindow = nil
            return
        }
        publishedScrubWindow = item.scrubWindow(at: itemTime, duration: duration)
        nowPlaying.update(
            item: item,
            itemTime: itemTime,
            duration: duration,
            rate: isPlaying ? speed.rawValue : 0,
            defaultRate: speed.rawValue
        )
        // Copied before iterating: an observer is allowed to deregister from
        // inside its own callback, which would otherwise mutate the dictionary
        // mid-loop. Same reasoning as `AppServices.notifyPlaybackObservers`.
        for observe in Array(nowPlayingObservers.values) { observe() }
    }
}

extension PlaybackController: AudioEngineDelegate {
    public func engine(_ engine: any AudioEngine, tickedAt seconds: TimeInterval) {
        handleTick(seconds)
    }

    // ~10s: durable writes. The RSS-era engine used 15s, which is how much
    // position a crash could cost.
    public func engineDurableTick(_ engine: any AudioEngine) {
        reportDurablePosition()
    }

    /// **Only the file this controller is playing right now.**
    ///
    /// The engine reports every item that ends, and this was once
    /// `object: nil` with no check: anything finishing ran `handlePartEnded`,
    /// whose whole job is to say "the thing you were listening to is over",
    /// reporting a durable position, scrobbling a completed play and advancing
    /// the queue. Three reports were that one line: a podcast replaced by an
    /// audiobook from the beginning two seconds in, the stale item from the
    /// previous track ending; "I picked up my phone and it skipped a song";
    /// and a playlist downloading in the background skipping the current
    /// track, because `adoptSources` swaps the streamed file out and the item
    /// it replaces reports its end on the way. An item replaced, pre-inserted,
    /// or never owned is not the current one finishing.
    public func engine(_ engine: any AudioEngine, itemEnded item: any AudioEngineItem) {
        guard item === playingPlayerItem else { return }
        handlePartEnded()
    }

    /// A file the device cannot decode, or one that gave up part way.
    ///
    /// Nothing observed this at all once, so an item that failed simply
    /// stopped: no error, no message, a play button that did nothing. Swapping
    /// a completed download in under playback is exactly where it bites: the
    /// *streamed* file was transcoded and the downloaded one is whatever is on
    /// the server. Both halves of the signal, the file that never opened and
    /// the one that stopped, funnel into `handleFailure`.
    public func engine(_ engine: any AudioEngine, itemFailed item: any AudioEngineItem, reason: String) {
        guard item === playingPlayerItem else { return }
        handleFailure(reason: reason)
    }

    /// The audio service went, and took the item with it. **Not a failure of
    /// the file**, and never sent down `handleFailure`: that path falls back
    /// to the stream and reports the file unplayable, and the download
    /// manager then deleted it. A whole 71 MB part of a book, the one being
    /// listened to, on 2026-11-17 (§3.98).
    public func engineLostMediaServices(_ engine: any AudioEngine) {
        handleMediaServicesReset(reason: "The audio service went away under the player")
    }

    /// A stream that has run out of buffer. Not a failure, but invisible, and
    /// an invisible stall is a play button that looks broken and gets tapped
    /// again, which pauses what was about to resume.
    public func engine(_ engine: any AudioEngine, itemStalled item: any AudioEngineItem) {
        guard item === playingPlayerItem else { return }
        handleStall()
    }

    public func engine(_ engine: any AudioEngine, itemRecovered item: any AudioEngineItem) {
        guard item === playingPlayerItem else { return }
        handleBufferRecovered()
    }

    /// The player moving on by itself: the watchdog behind
    /// `reconcileCurrentItem`.
    public func engineCurrentItemChanged(_ engine: any AudioEngine) {
        reconcileCurrentItem()
    }
}
