import Foundation

#if canImport(WatchConnectivity)
import WatchConnectivity
#if canImport(UIKit)
import UIKit
#endif

/// Sends `WatchNowPlayingPayload` updates to a paired Watch and applies the
/// `WatchCommand`s it sends back — the Watch's equivalent of
/// `RemoteCommandBridge`'s relationship to `MPRemoteCommandCenter`, except the
/// other end is a physically separate device rather than an in-process system
/// framework.
///
/// Guarded by `#if canImport(WatchConnectivity)`, the same reasoning
/// `AudioSessionManager` already uses around `AVAudioSession`: true on iOS,
/// false on macOS, so the `swift test` path in `Package.swift` is unaffected.
///
/// Owned by `AppServices` and started alongside `CarAudioObserver` in
/// `QuietCastApp.init()` — it has to exist before the phone's own window
/// does, for the same reason CarPlay does: WatchConnectivity can relaunch the
/// phone's background process to deliver a command before any view has run.
@MainActor
public final class PhoneWatchConnectivityCoordinator: NSObject {
    private weak var player: PlaybackController?
    private var session: WCSession?
    private var pushLoop: Task<Void, Never>?
    /// This coordinator's registration with
    /// `PlaybackController.observeNowPlaying`, held so it can be withdrawn.
    private var nowPlayingObserver: UUID?
    private var lastPushed: WatchNowPlayingPayload?
    private var lastPushedAt: Date?

    /// Artwork already downsized for the item on screen, so a pause/resume
    /// tick does not re-fetch and re-encode the same cover every time.
    private var artworkItem: MediaID?
    private var artworkJPEG: Data?

    public init(player: PlaybackController) {
        self.player = player
        super.init()
    }

    public func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        self.session = session

        // **This used to poll once a second**, because the callbacks it wanted
        // were single-slot closures already claimed by `AppServices`
        // (`onActiveItemChanged`, `onDurablePosition`) and neither of them
        // fires on pause or resume anyway. `PlaybackController.observeNowPlaying`
        // is the hook that actually matches: it runs on exactly the transitions
        // the lock screen republishes for — play, pause, seek, skip, speed,
        // stall, track boundary — and on nothing else.
        //
        // The Watch does not need a per-second clock. `WatchNowPlayingPayload`
        // carries `updatedAt` and `rate` so the watch face extrapolates elapsed
        // time itself, which is the same trick
        // `MPNowPlayingInfoPropertyElapsedPlaybackTime` relies on.
        nowPlayingObserver.map { player?.removeNowPlayingObserver($0) }
        nowPlayingObserver = player?.observeNowPlaying { [weak self] in
            Task { await self?.tick() }
        }

        // **A slow heartbeat survives, and it is not the poll in disguise.**
        // Two things change with no playback transition behind them:
        // `canReachWatch` (the app coming to the foreground on the wrist, a
        // watch going out of range and back), and the freshness of `updatedAt`
        // on a payload the Watch may have been holding for a while. Thirty
        // seconds is thirty times cheaper than what it replaces, and
        // `WatchPushDecision` still refuses anything that would be a repeat.
        pushLoop?.cancel()
        pushLoop = Task { [weak self] in
            while !Task.isCancelled {
                // **`guard let`, not `self?.tick()`.** With the optional call, a
                // coordinator that had gone away left this loop running for the
                // life of the process — waking forever to send a message to
                // nobody. `stop()` was the only thing that cancelled it, and
                // nothing calls `stop()` on the way to deallocation.
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: .seconds(Self.heartbeatSeconds))
            }
        }
    }

    /// How often the safety-net tick runs when nothing is happening. See
    /// `start()` for why it is not zero and not one.
    static let heartbeatSeconds = 30

    public func stop() {
        pushLoop?.cancel()
        pushLoop = nil
        // The player outlives this object, so a registration left behind is a
        // closure it calls for the rest of the process. Same reasoning as
        // `CarPlayCoordinator.stop()`.
        if let nowPlayingObserver {
            player?.removeNowPlayingObserver(nowPlayingObserver)
            self.nowPlayingObserver = nil
        }
    }

    /// Cancels the poll loop, and drops this object as `WCSession`'s delegate.
    ///
    /// `WCSession.default` is a **process-wide singleton that holds its
    /// delegate strongly**, so leaving it set outlives this object by
    /// definition and hands Watch commands to a coordinator nobody is using.
    /// Nothing calls `stop()` on the way to deallocation, so this is the only
    /// place the cleanup can go.
    isolated deinit {
        pushLoop?.cancel()
        if let nowPlayingObserver { player?.removeNowPlayingObserver(nowPlayingObserver) }
        if session?.delegate === self { session?.delegate = nil }
    }

    /// Whether there is a Watch at the other end that could receive anything.
    ///
    /// `activationState == .activated` is **not** that question, and treating it
    /// as though it were is what filled a real device's log with
    /// `WCErrorCodeWatchAppNotInstalled`, twice per push, for the whole session.
    /// A session activates perfectly happily on a phone with no Watch paired at
    /// all; every `updateApplicationContext` then throws, and the throw was
    /// swallowed by `try?`, so nothing above ever learned it was shouting into
    /// an empty room.
    ///
    /// The cost was not only noise. `tick` builds a payload before it asks
    /// `WatchPushDecision` anything, and building one resolves cover art —
    /// a download, a decode, a redraw and a JPEG encode, once per track — so a
    /// phone with no Watch was doing all of that on a mobile connection for
    /// output that could never arrive.
    private var canReachWatch: Bool {
        guard let session, session.activationState == .activated else { return false }
        #if os(iOS)
        return session.isPaired && session.isWatchAppInstalled
        #else
        return true
        #endif
    }

    private func tick() async {
        // Before the payload, not after: see `canReachWatch`.
        guard canReachWatch else { return }

        guard let player, let item = player.item else {
            if lastPushed != nil { clearWatch() }
            return
        }

        // The cover first, and everything else read after it. This awaited
        // the fetch half way through building the payload, so a track change
        // during it sent the old title with the new song's clock (pre-
        // submission hardening R6, from the concurrency sweep). A changed item
        // is left to the tick its own change brings.
        let artworkJPEG = await artwork(for: item)
        guard self.player?.item?.id == item.id else { return }

        let chapter = item.chapter(at: player.itemTime)
        let chapterTitle = (chapter?.title != item.subtitle) ? chapter?.title : nil
        // The chapter's progress, as on the phone, the lock screen and the car
        // (`PlaybackItem.scrubWindow`). The Watch only draws it.
        let window = item.scrubWindow(at: player.itemTime, duration: player.duration)
        let payload = WatchNowPlayingPayload(
            title: item.title,
            subtitle: item.subtitle,
            chapterTitle: chapterTitle,
            artworkJPEG: artworkJPEG,
            itemTime: window.elapsed(at: player.itemTime),
            duration: window.length,
            rate: player.isPlaying ? player.speed.rawValue : 0,
            updatedAt: Date(),
            // The listener's own intervals, so the Watch's buttons match the
            // phone's rather than a hard-coded 15/30. `listening` is nil only
            // before `AppServices` has wired it, in which case the payload's
            // own defaults are the same numbers the settings would have.
            skipBackSeconds: player.listening?.skipBackSeconds ?? WatchSkip.defaultBack,
            skipForwardSeconds: player.listening?.skipForwardSeconds ?? WatchSkip.defaultForward
        )

        guard WatchPushDecision.shouldPush(
            previous: lastPushed, current: payload, now: Date(), lastPushedAt: lastPushedAt
        ) else { return }

        push(payload)
    }

    private func push(_ payload: WatchNowPlayingPayload) {
        guard let session, canReachWatch else { return }
        lastPushed = payload
        lastPushedAt = Date()
        guard let data = try? JSONEncoder().encode(payload) else { return }
        do {
            try session.updateApplicationContext(["payload": data])
        } catch {
            // Logged rather than discarded. This was `try?`, which is how a
            // permanent, knowable condition — no Watch app on the other end —
            // went unnoticed until it showed up in a device log as hundreds of
            // identical failures.
            PlaybackLog.session.error(
                "Watch context update failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    private func clearWatch() {
        lastPushed = nil
        lastPushedAt = nil
        artworkItem = nil
        artworkJPEG = nil
        guard let session, canReachWatch else { return }
        try? session.updateApplicationContext([:])
    }

    /// Resolves and downsizes cover art for the Watch.
    private func artwork(for item: PlaybackItem) async -> Data? {
        if artworkItem == item.id { return artworkJPEG }

        let downsized = await Self.firstCover(
            for: item, resolve: player?.resolveArtworkURL, fetch: Self.fetchAndDownsize
        )
        // Only cache against the item that was current when the fetch
        // started, so a track change mid-fetch does not stamp the new
        // item's cache slot with the old cover.
        guard player?.item?.id == item.id else { return downsized }
        artworkItem = item.id
        artworkJPEG = downsized
        return downsized
    }

    /// The first of the lock screen's covers for `item` that yields a
    /// picture: `NowPlayingPresenter.artworkCandidates`, in order, each
    /// resolved only when the one before it gave nothing, the lock screen's
    /// way.
    ///
    /// This used to leave `.remote` unresolved, "exactly as
    /// `NowPlayingPresenter` does", which stopped being true when §3.45 gave
    /// the presenter the server store's resolver; a downloaded playlist's
    /// tracks carry `.remote`, so the Watch drew a grey square for them while
    /// the lock screen and the car drew the cover (pre-submission hardening
    /// R6). `resolve` is `PlaybackController.resolveArtworkURL`, the same
    /// closure the presenter is handed.
    nonisolated static func firstCover(
        for item: PlaybackItem,
        resolve: (@Sendable (ArtworkRef) async -> URL?)?,
        fetch: (URL) async -> Data?
    ) async -> Data? {
        for reference in NowPlayingPresenter.artworkCandidates(for: item) {
            let url: URL?
            switch reference {
            case let .url(value), let .local(value): url = value
            case .remote: url = await resolve?(reference)
            case .none: url = nil
            }
            guard let url else { continue }
            if let data = await fetch(url) { return data }
        }
        return nil
    }

    /// **On no actor's thread** (1.4, FI3). As a static of a main-actor
    /// class this was the main actor's: the decode, the redraw at 180
    /// points and the JPEG encode, for each new item with a Watch paired.
    @concurrent nonisolated private static func fetchAndDownsize(_ url: URL) async -> Data? {
        // Pinned, not `.shared`. See `PinnedHosts`. And through `data(from:)`,
        // which signs the cover for this request: the URL itself is unsigned.
        guard let (data, _) = try? await PinnedURLSession.data(from: url) else { return nil }
        #if canImport(UIKit)
        // Decoded through the thumbnailer, never whole (HS7).
        guard let thumbnail = CoverDecoding.thumbnail(data, maxPixelSize: 360) else { return nil }
        let image = UIImage(cgImage: thumbnail)
        // Stretched to a small square rather than aspect-fitted: watch covers
        // are drawn at a fixed square frame, and every cover this app sees
        // already comes from a server as a roughly square thumbnail, so the
        // simpler transform is the honest tradeoff here.
        let side: CGFloat = 180
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let resized = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return resized.jpegData(compressionQuality: 0.6)
        #else
        return nil
        #endif
    }

    private func handle(_ command: WatchCommand) {
        guard let player else { return }
        switch command {
        case .playPause:
            player.togglePlayPause()
        case let .skip(seconds):
            player.skip(by: seconds)
        }
    }
}

extension PhoneWatchConnectivityCoordinator: WCSessionDelegate {
    public nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
    ) {
        if let error {
            PlaybackLog.session.error("Watch session activation failed: \(LogSafe.describe(error), privacy: .public)")
        }
    }

    #if os(iOS)
    /// A Watch was paired, unpaired, or the Watch app was installed or removed.
    ///
    /// `canReachWatch` gates every push on that state, and the 1-second loop
    /// re-reads it, so recovery needs nothing here — except that `lastPushed`
    /// may describe a payload sent to a Watch that has since gone away.
    /// Clearing it means the first push to a Watch that reappears is a full
    /// one rather than being deduplicated against a conversation the other end
    /// no longer remembers.
    public nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.lastPushed = nil
            self?.lastPushedAt = nil
        }
    }

    public nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    // A second Watch was switched to. Reactivating is what Apple's own
    // documentation asks for here, and it is what lets that Watch's session
    // pick this coordinator back up rather than being left permanently
    // deactivated.
    public nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif

    public nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let data = message["command"] as? Data,
              let command = try? JSONDecoder().decode(WatchCommand.self, from: data)
        else { return }
        Task { @MainActor [weak self] in
            self?.handle(command)
        }
    }
}
#endif
