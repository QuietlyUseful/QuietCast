#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// The audio engine port's Apple half: one `AVQueuePlayer`.
///
/// Every registration below that can name a queue names `.main`, so the
/// `assumeIsolated` that follows states a fact rather than an assumption; the
/// two that cannot (KVO, and the seek completion) hop instead (CLAUDE.md,
/// state-of-the-app §3.29). Moved here unchanged from `PlaybackController`.
@MainActor
final class AVQueuePlayerEngine: AudioEngine {
    /// Replaced by `rebuild()`, and by nothing else.
    private(set) var player = AVQueuePlayer()
    weak var delegate: (any AudioEngineDelegate)?

    private var uiObserver: Any?
    private var durableObserver: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var currentItemObservation: NSKeyValueObservation?
    /// KVO on the watched item. Replaced with it, so an observation outliving
    /// its item cannot report a failure that belongs to audio nobody is
    /// listening to any more.
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?

    /// Half a second: below the threshold anyone notices, and far more reliable
    /// than demanding an exact frame. Demanding one makes AVPlayer decode from
    /// the previous keyframe, which on a compressed stream is slow enough to
    /// look like the seek was ignored, and can be refused outright.
    private static let seekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    init() {
        configure()
        install()
    }

    private func configure() {
        player.automaticallyWaitsToMinimizeStalling = true
        #if DEBUG
        player.isMuted = Self.isSilencedForTests
        #endif
    }

    /// See `AudioEngine.rebuild`. Everything that named the old player goes
    /// with it: its time observers can only be removed from the player that
    /// made them, and a KVO left on it would report a dead object's news.
    func rebuild() {
        let volume = player.volume
        uninstall()
        player.removeAllItems()
        player = AVQueuePlayer()
        configure()
        player.volume = volume
        install()
    }

    private func uninstall() {
        if let uiObserver { player.removeTimeObserver(uiObserver) }
        if let durableObserver { player.removeTimeObserver(durableObserver) }
        uiObserver = nil
        durableObserver = nil
        for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
        notificationObservers = []
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        statusObservation?.invalidate()
        bufferObservation?.invalidate()
        statusObservation = nil
        bufferObservation = nil
        watchedItem = nil
    }

    /// Whether an item's error is the audio service having gone, which is
    /// news about the player and says nothing about the file.
    nonisolated static func isLostMediaServices(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        // `AVError.Code.mediaServicesWereReset`, by number: the case has no
        // name on macOS, where `swift build` checks this file.
        return error.domain == AVFoundationErrorDomain && error.code == -11_819
    }

    #if DEBUG
    /// A simulator plays through the Mac's own speakers, and has no mute of
    /// its own: a tour played the showcase music into the developer's meeting
    /// (19 Oct 2026). So the unit tests' host, and the app launched by a UI
    /// test (`-quietcastMuted`), play muted. Muted, not paused: the player's
    /// clock, its boundaries and its notifications run exactly as they would
    /// aloud, and `volume`, which the sleep fade owns, is left alone.
    /// Debug builds only; `qc release` checks the Release binary for it.
    static var isSilencedForTests: Bool {
        let process = ProcessInfo.processInfo
        return process.arguments.contains("-quietcastMuted")
            || process.environment["XCTestConfigurationFilePath"] != nil
            || process.environment["XCTestBundlePath"] != nil
    }
    #endif

    isolated deinit {
        if let uiObserver { player.removeTimeObserver(uiObserver) }
        if let durableObserver { player.removeTimeObserver(durableObserver) }
        for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
        currentItemObservation?.invalidate()
        statusObservation?.invalidate()
        bufferObservation?.invalidate()
    }

    func makeItem(url: URL) -> any AudioEngineItem {
        // Through `PinnedStream`, which hands back a plain item unless the
        // server's certificate is one the listener pinned.
        PinnedStream.playerItem(for: url)
    }

    func append(_ item: any AudioEngineItem) {
        player.insert(Self.playerItem(item), after: nil)
    }

    func remove(_ item: any AudioEngineItem) {
        player.remove(Self.playerItem(item))
    }

    func removeAll() {
        player.removeAllItems()
    }

    var currentItem: (any AudioEngineItem)? { player.currentItem }

    var currentTime: TimeInterval? {
        let time = player.currentTime()
        guard time.isNumeric, time.seconds.isFinite else { return nil }
        return time.seconds
    }

    func seek(to seconds: TimeInterval, completion: @escaping @MainActor () -> Void) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: Self.seekTolerance,
            toleranceAfter: Self.seekTolerance
        ) { _ in
            // Hopped, not assumed. See `onMainQueue`: AVPlayer's seek
            // completion carries no queue guarantee.
            Self.onMainQueue(completion)
        }
    }

    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }

    func pause() {
        player.pause()
    }

    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }

    var control: AudioEngineControl {
        switch player.timeControlStatus {
        case .playing: .playing
        case .paused: .paused
        case .waitingToPlayAtSpecifiedRate: .waiting(player.reasonForWaitingToPlay?.rawValue ?? "unknown")
        @unknown default: .waiting("unknown")
        }
    }

    func watch(_ item: (any AudioEngineItem)?) {
        statusObservation?.invalidate()
        bufferObservation?.invalidate()
        statusObservation = nil
        bufferObservation = nil
        guard let item else { return }
        let playerItem = Self.playerItem(item)

        // KVO fires on whatever thread the change happened on, and
        // `AVPlayerItem` is not `Sendable`, so everything needed is read out
        // here, as values, and only the identity crosses over. The file that
        // will not open at all never posts `failedToPlayToEndTime`: this is
        // its only signal.
        statusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let reason = observed.error.map(LogSafe.describe) ?? "the file would not open"
            let lostServices = Self.isLostMediaServices(observed.error)
            let identity = ObjectIdentifier(observed)
            Task { @MainActor in
                guard let self, let watched = self.watched(identity) else { return }
                if lostServices {
                    self.delegate?.engineLostMediaServices(self)
                } else {
                    self.delegate?.engine(self, itemFailed: watched, reason: reason)
                }
            }
        }

        bufferObservation = playerItem.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observed, _ in
            guard observed.isPlaybackLikelyToKeepUp else { return }
            let identity = ObjectIdentifier(observed)
            Task { @MainActor in
                guard let self, let watched = self.watched(identity) else { return }
                self.delegate?.engine(self, itemRecovered: watched)
            }
        }
        watchedItem = playerItem
    }

    private weak var watchedItem: AVPlayerItem?
    private nonisolated static let lostServicesMark = "\u{0}media services were lost"

    private func watched(_ identity: ObjectIdentifier) -> AVPlayerItem? {
        guard let watchedItem, ObjectIdentifier(watchedItem) == identity else { return nil }
        return watchedItem
    }

    private func install() {
        // ~0.2s: smooth enough for a scrubber without waking the CPU needlessly.
        uiObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, time.isNumeric else { return }
                self.delegate?.engine(self, tickedAt: time.seconds)
            }
        }

        // ~10s: durable writes. The RSS-era engine used 15s, which is how much
        // position a crash could cost.
        durableObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 10, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.delegate?.engineDurableTick(self)
            }
        }

        // The player moving on by itself. `queue: .main` is not on offer for
        // KVO, so this hops rather than asserting, per §3.29.
        currentItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.delegate?.engineCurrentItemChanged(self)
            }
        }

        // `object: nil` here, and **the controller matches the object against
        // the file it handed over**: subscribing to one item at a time would
        // miss the moment it is replaced, and every `AVPlayerItem` in the
        // process posts these. See `PlaybackController.engine(_:itemEnded:)`.
        observe(AVPlayerItem.didPlayToEndTimeNotification) { engine, item, _ in
            engine.delegate?.engine(engine, itemEnded: item)
        }
        // By its shape: an AVFoundation error's words can name the stream, and
        // the reason is logged in the clear. See `LogSafe`. Read off the
        // notification before the hop: its `userInfo` is not `Sendable`.
        observe(AVPlayerItem.failedToPlayToEndTimeNotification, reason: { notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            // Told apart before the hop, and carried as the reason's absence:
            // the audio service going is not this file failing.
            if Self.isLostMediaServices(error) { return Self.lostServicesMark }
            return error.map(LogSafe.describe)
        }) { engine, item, reason in
            if reason == Self.lostServicesMark {
                engine.delegate?.engineLostMediaServices(engine)
            } else {
                engine.delegate?.engine(engine, itemFailed: item, reason: reason ?? "stopped playing")
            }
        }
        observe(AVPlayerItem.playbackStalledNotification) { engine, item, _ in
            engine.delegate?.engine(engine, itemStalled: item)
        }
    }

    private func observe(
        _ name: Notification.Name,
        reason: @escaping @Sendable (Notification) -> String? = { _ in nil },
        _ handle: @escaping @MainActor (AVQueuePlayerEngine, AVPlayerItem, String?) -> Void
    ) {
        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            let why = reason(notification)
            MainActor.assumeIsolated {
                guard let self, let item else { return }
                handle(self, item, why)
            }
        })
    }

    /// Runs `body` on the main actor from a callback that may arrive anywhere.
    ///
    /// **AVPlayer's seek completion handler guarantees no queue.** There is no
    /// queue parameter to pass, and the SDK declares it `NS_SWIFT_NONISOLATED`
    /// with an `NS_SWIFT_SENDABLE` block. `assumeIsolated` there would be an
    /// assertion that traps when wrong, exactly how the first TestFlight build
    /// died. Always `async`, even when already on main, so the ordering does
    /// not depend on which thread AVFoundation picked.
    private nonisolated static func onMainQueue(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(body)
        }
    }

    private static func playerItem(_ item: any AudioEngineItem) -> AVPlayerItem {
        // Only this engine makes items, and it makes `AVPlayerItem`s.
        item as! AVPlayerItem
    }
}

extension AVPlayerItem: AudioEngineItem {
    public var engineStatus: AudioEngineItemStatus {
        switch status {
        case .readyToPlay: .ready
        case .failed: .failed
        default: .unknown
        }
    }

    public var playedSeconds: TimeInterval? {
        let time = currentTime()
        guard time.isNumeric, time.seconds.isFinite else { return nil }
        return time.seconds
    }
}

extension PlaybackController {
    /// The Apple engine. Builds the controller the app and the tests have
    /// always built.
    public convenience init(
        session: AudioSessionControlling = AudioSessionManager(),
        nowPlaying: NowPlayingPresenting = NowPlayingPresenter()
    ) {
        self.init(
            engine: AVQueuePlayerEngine(),
            session: session,
            nowPlaying: nowPlaying,
            remoteCommands: { RemoteCommandBridge(controller: $0) }
        )
    }

    /// The `AVQueuePlayer` underneath, for the tests that play real files.
    var player: AVQueuePlayer { (engine as! AVQueuePlayerEngine).player }
}
#endif
