#if canImport(MediaPlayer)
import AVFoundation
import Foundation
import MediaPlayer

public struct AudioSessionManager: AudioSessionControlling {
    /// One change to the session: activate for a kind, or deactivate.
    enum Change: Sendable, Equatable {
        case activate(forSpokenWord: Bool)
        case deactivate
    }

    /// Where session changes run: one serial queue, never the main thread.
    ///
    /// **A queue rather than an actor, for ordering.** Work is enqueued
    /// synchronously by the caller, so it runs in the order it was asked for.
    /// Two unstructured tasks calling into an actor promise no such thing, and
    /// a `stop()` whose deactivation ran after the next `play()`'s activation
    /// would leave audio playing into a released session.
    private let queue: DispatchQueue
    /// Applies a change. The real session by default; replaced only by tests,
    /// which record where it ran rather than touch the machine's audio.
    private let apply: @Sendable (Change) throws -> Void

    public init() {
        self.init(
            queue: DispatchQueue(label: "uk.co.quietlyuseful.quietcast.audio-session", qos: .userInitiated),
            apply: Self.applyToSystem
        )
    }

    init(queue: DispatchQueue, apply: @escaping @Sendable (Change) throws -> Void) {
        self.queue = queue
        self.apply = apply
    }

    public func activate(forSpokenWord: Bool) async throws {
        let apply = self.apply
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try apply(.activate(forSpokenWord: forSpokenWord))
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Enqueued and not waited for: nothing needs the session released before
    /// it carries on, and the queue keeps it ahead of any later activation.
    public func deactivate() throws {
        let apply = self.apply
        queue.async {
            do {
                try apply(.deactivate)
            } catch {
                PlaybackLog.session.error(
                    "Deactivating the session failed: \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }
    }

    /// What a change does to the real `AVAudioSession`. Runs on `queue`.
    ///
    /// The synchronous `setActive` is kept rather than iOS 27's
    /// `activate(options:completionHandler:)`: the hang risk Xcode reports is
    /// about the main thread, and this never runs there. The new call would
    /// add a version split and an extra hop to a queue whose only job is
    /// already to wait on it.
    private static func applyToSystem(_ change: Change) throws {
        switch change {
        case let .activate(forSpokenWord):
            try configureAndActivate(forSpokenWord: forSpokenWord)
        case .deactivate:
            #if os(iOS)
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    private static func configureAndActivate(forSpokenWord: Bool) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // `.spokenAudio` is not cosmetic: it changes how the system ducks and
        // resumes around interruptions, and it is what CarPlay expects for books
        // and podcasts. Music wants the default mode.
        let mode: AVAudioSession.Mode = forSpokenWord ? .spokenAudio : .default

        // **Only when it actually differs.** `setCategory` was called
        // unconditionally on every `play()`, and reconfiguring a *live* session
        // is not free: changing the mode tears down and rebuilds the IO unit
        // underneath whatever is currently rendering into it. Every manual tap
        // on a track paid that cost even when nothing about the session was
        // changing — music to music sets the identical triple — and the one
        // case where something *was* changing is the one that got reported:
        // going from an audiobook to a downloaded playlist is a live
        // `.spokenAudio` to `.default` swap, applied here before
        // `loadCurrentPart` has removed the old item, with the next line
        // setting a rate on the rebuilt unit a few microseconds later.
        //
        // The symptom that path produces is the hard one, because nothing
        // fails: `setCategory` and `setActive` both return cleanly, `status`
        // goes `.playing`, Now Playing publishes the right track, and no sound
        // comes out. Skipping the reconfiguration when the session is already
        // what we are about to ask for removes the teardown from every case
        // except a genuine spoken-word/music switch, and leaves that one
        // switch as the only place it can still happen.
        if session.category != .playback
            || session.mode != mode
            || session.routeSharingPolicy != .longFormAudio {
            try session.setCategory(.playback, mode: mode, policy: .longFormAudio)
        }

        // Still unconditional, deliberately. There is no `isActive` to read
        // back, so skipping this would mean trusting a flag this type does not
        // own about a session the *system* can deactivate without telling it —
        // an interruption that ended without `.shouldResume`, a route that went
        // away. Getting that wrong is silence, which is the bug being fixed,
        // and `setActive(true)` on an already-active session is cheap and
        // causes no route change.
        try session.setActive(true)
        #endif
    }

    /// What the session and its route **actually are**, for the log.
    ///
    /// Read back from the system rather than from anything this app believes,
    /// because the failure this exists for is the one where every call
    /// succeeded and no audio arrived — see `PlaybackController`'s audibility
    /// check. `outputVolume` and the output port list are in here because
    /// "silent" has mundane causes too, and a log that cannot rule them out
    /// costs a round trip with a listener to do it by hand.
    public var stateDescription: String {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        return """
            category \(session.category.rawValue), mode \(session.mode.rawValue), \
            policy \(session.routeSharingPolicy.rawValue), \
            out [\(outputs.isEmpty ? "none" : outputs)], \
            volume \(String(format: "%.2f", session.outputVolume)), \
            otherAudio \(session.isOtherAudioPlaying)
            """
        #else
        return "unavailable"
        #endif
    }

    /// Both halves of the question, because iOS answers it in two properties and
    /// only one of them is about apps.
    ///
    /// `isOtherAudioPlaying` is the direct answer. `secondaryAudioShouldBeSilencedHint`
    /// catches the case it misses — another app playing something it has told the
    /// system is the main event, such as a video — and is the hint Apple asks
    /// apps to consult before adding audio of their own.
    public var isOtherAudioPlaying: Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint
        #else
        return false
        #endif
    }
}

public final class NowPlayingPresenter: NowPlayingPresenting, @unchecked Sendable {
    /// The item whose artwork is **on screen**, so it is fetched once per item
    /// rather than on every pause, seek and position update.
    private var artworkItem: MediaID?
    /// The fetch in flight, so an update arriving mid-download does not start a
    /// second one.
    private var artworkFetch: Task<Void, Never>?

    /// For a test: until the cover being fetched has arrived or been given
    /// up on. A fixed wait in its place was right until the decode moved
    /// off the main actor, and then only usually.
    @MainActor
    func artworkSettled() async {
        await artworkFetch?.value
    }
    /// Turns a `.remote` cover token into a URL. See `setArtworkResolver`.
    @MainActor private var resolveArtworkURL: (@Sendable (ArtworkRef) async -> URL?)?

    /// How cover bytes are fetched. Replaced only by tests.
    ///
    /// Pinned rather than `URLSession.shared`, because a self-signed home server
    /// the user trusted in this app must still hand over its cover art. It is a
    /// seam because the interesting behaviour here is what happens when a server
    /// answers **200 with something that is not an image** — which cannot be
    /// staged through a real session, and which left the lock screen blank for a
    /// whole track before anything retried.
    ///
    /// Through `data(from:)`, which signs the cover for this one request and
    /// redacts any error it throws. The error is logged below as `.public`, and
    /// a `URLError`'s description is its whole URL: until 2026-10-03, a cover
    /// that failed to load put the listener's credential in the system log.
    @MainActor var fetchArtworkData: @Sendable (URL) async throws -> Data = { url in
        try await PinnedURLSession.data(from: url).0
    }

    public init() {}

    /// The position last published, and when, so a dictionary written again
    /// for another reason can carry the position on. See `carryingPosition`.
    @MainActor private var published: (elapsed: TimeInterval, rate: Double, at: ContinuousClock.Instant)?

    /// `info` with its position moved on to now, at the rate last published.
    ///
    /// **A cover arriving rewrote the position the track had when it began.**
    /// The system takes a dictionary's elapsed time as true at the moment it is
    /// written, so writing the old one back, a second after the track started,
    /// set the car a second behind the audio for the rest of the song.
    @MainActor
    private func carryingPosition(_ info: [String: Any]) -> [String: Any] {
        guard let published else { return info }
        var info = info
        let since = (ContinuousClock.now - published.at).components
        var elapsed = published.elapsed
            + published.rate * (Double(since.seconds) + Double(since.attoseconds) / 1e18)
        if let length = info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval, length > 0 {
            elapsed = min(elapsed, length)
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        return info
    }

    @MainActor
    public func setArtworkResolver(_ resolve: (@Sendable (ArtworkRef) async -> URL?)?) {
        resolveArtworkURL = resolve
    }

    @MainActor
    public func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {
        update(item: item, itemTime: itemTime, duration: duration, rate: rate, defaultRate: 1.0)
    }

    /// `defaultRate` is the speed playback resumes at: the listener's chosen
    /// speed, not always 1. It was published as 1 whatever the speed was, and
    /// CarPlay's rate button, which shows the rate, read "0×" whenever
    /// playback was paused (CarPlay simulator, 2026-09-27).
    @MainActor
    public func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double, defaultRate: Double) {
        // The chapter, not the book, as the player's own scrubber shows it:
        // see `PlaybackItem.scrubWindow`. The controller republishes as a
        // chapter ends, since the system extrapolates past `duration` without
        // being told, and maps a scrub back through the same window.
        let window = item.scrubWindow(at: itemTime, duration: duration)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyPlaybackDuration: window.length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: window.elapsed(at: itemTime),
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: defaultRate
        ]
        if let chapter = window.chapter, let number = item.chapters.firstIndex(of: chapter) {
            info[MPNowPlayingInfoPropertyChapterNumber] = number
            info[MPNowPlayingInfoPropertyChapterCount] = item.chapters.count
        }

        if let subtitle = item.subtitle {
            info[MPMediaItemPropertyArtist] = subtitle
        }

        // Chapter titles belong here for books: the lock screen showing "Chapter
        // 14" rather than a filename is most of what makes an audiobook player
        // feel finished.
        //
        // **Only when it is different information.** This used to fall back to
        // `item.subtitle` — the same string already published as the artist —
        // so CarPlay, which draws artist and album as one line, rendered
        // "Idepen • Mononome" twice and overflowed it into the track title
        // above. There is one subtitle and it is the artist; inventing an album
        // from it says nothing new and costs a line of overlap.
        if let chapter = item.chapter(at: itemTime), chapter.title != item.subtitle {
            info[MPMediaItemPropertyAlbumTitle] = chapter.title
        } else if let album = item.album, album != item.subtitle {
            // A track's real album, now that one is captured: different
            // information, so the rule above is kept.
            info[MPMediaItemPropertyAlbumTitle] = album
        }

        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue

        // **Which item this is, so a write is not a new one.** Without it the
        // system gives every dictionary a random content item id, and each
        // play, pause, seek and cover replaced the item anything was reading.
        // In the car (2026-10-20) CarPlay's own Play command caused a write
        // 0.3s before CarPlay asked for the cover of the item it had been
        // shown: "Got nil items for artwork request", cached against the
        // cover's hash, which a republish cannot change, and a placeholder
        // for the rest of the drive. Measured in the Simulator: with this set,
        // a write for the same item invalidates nothing. The other writes in
        // this file start from the published dictionary, so they carry it.
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = item.id.description

        // Keep whatever artwork was already published while a new one loads,
        // rather than blanking the lock screen between tracks.
        if let existing = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = existing
        }

        NowPlayingTrace.publishing(info, from: "presenter.update rate \(rate) default \(defaultRate)")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        published = (window.elapsed(at: itemTime), rate, .now)
        publishPlaybackState(Self.playbackState(forRate: rate))

        // Only when the item actually changes. Refetching on every update meant
        // a network request per pause and per seek.
        //
        // `artworkFetch` rather than a plain "have I started one" flag: the id
        // used to be stamped *before* the fetch, so a cover that failed once —
        // a car connecting with the network not yet up, which is the normal way
        // a drive starts — was never asked for again, and the item played to the
        // end with no artwork anywhere.
        if artworkItem != item.id, artworkFetch == nil {
            loadArtwork(for: item)
        }
    }

    /// Which transport button CarPlay draws.
    ///
    /// **`nowPlayingInfo` alone does not say whether audio is playing.** The
    /// playback rate in it drives how the system extrapolates elapsed time
    /// between updates — which is why the CarPlay scrubber counted up correctly
    /// — but `CPNowPlayingTemplate` takes the play/pause button from
    /// `playbackState`, and that was never set. So a podcast started from the
    /// car played, the timer ran, and the button said Play. Pressing it sent a
    /// `playCommand`, which is the one thing that made the system's own
    /// bookkeeping agree; only then did Pause appear.
    ///
    /// Apple's documentation is explicit that a CarPlay app must set this. It
    /// costs nothing on the lock screen, which infers the same thing from the
    /// rate, and it is the entire fix in the car.
    nonisolated static func playbackState(forRate rate: Double) -> MPNowPlayingPlaybackState {
        rate > 0 ? .playing : .paused
    }

    /// The last state actually handed to `MPNowPlayingInfoCenter`.
    ///
    /// `update` runs on every seek, pause, resume, stall and track change, and
    /// each assignment to `playbackState` makes iOS log
    /// `[MRNowPlaying] Ignoring setPlaybackState because application does not
    /// contain entitlement com.apple.mediaremote.set-playback-state`. **That
    /// line is not a bug to fix, and the assignment is not one to remove**:
    /// `com.apple.mediaremote.set-playback-state` is a private entitlement no
    /// third-party app can hold, so on iOS the system derives play/pause from
    /// the audio session and `MPNowPlayingInfoPropertyPlaybackRate` — which
    /// this method publishes and which is what makes the lock screen correct.
    /// Apple's CarPlay guidance still asks for `playbackState` to be set, and
    /// the §3.x car fix was observed to work, so it stays. Writing it only when
    /// it changes keeps that intact while cutting the log line down to the
    /// handful of real transitions.
    @MainActor private var publishedPlaybackState: MPNowPlayingPlaybackState?

    @MainActor
    private func publishPlaybackState(_ state: MPNowPlayingPlaybackState) {
        guard publishedPlaybackState != state else {
            NowPlayingTrace.playbackState(state, skipped: true)
            return
        }
        NowPlayingTrace.playbackState(state, skipped: false)
        publishedPlaybackState = state
        MPNowPlayingInfoCenter.default().playbackState = state
    }

    /// Publishes the cover again, as a new artwork object, for a screen that
    /// has only just appeared: a car connecting.
    ///
    /// **A car that connects in the middle of a track was shown no cover**
    /// (developer's CarPlay simulator, 2026-10-04): the cover was published at
    /// the start of the track, before the car existed, and `update` carries
    /// that same object forward on every publish after it, so nothing the car
    /// was there to see ever handed it over. The trace showed the cover in
    /// `nowPlayingInfo` the whole time, and a placeholder on the car. The
    /// object is rebuilt rather than written back, because the same object
    /// written again is the very thing that had not reached it.
    ///
    /// **A new object is not a new cover to the car, though.** The system
    /// names a cover by a hash of its image (measured in the Simulator,
    /// 2026-10-20: a new object and a new `UIImage` of the same pixels kept
    /// the same artwork id), and CarPlay caches by that name, a failure
    /// included. So this cannot undo a cover the car failed to fetch; what
    /// prevents the failure is the item keeping its identity across writes,
    /// in `update`.
    ///
    /// With no cover yet, the item is forgotten as fetched, so the next
    /// `update` asks for it.
    @MainActor
    public func republishArtwork() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        guard let existing = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork else {
            if artworkFetch == nil { artworkItem = nil }
            return
        }
        let bounds = existing.bounds.size
        guard bounds.width > 0, bounds.height > 0, let image = existing.image(at: bounds) else { return }
        // Through `artwork(showing:bounds:)`, never built here: see there.
        info[MPMediaItemPropertyArtwork] = Self.artwork(showing: image, bounds: bounds)
        info = carryingPosition(info)
        NowPlayingTrace.publishing(info, from: "artwork republished")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Fetches cover art and attaches it to the lock screen.
    ///
    /// Separate from `update` because it is a network round trip and the rest of
    /// the Now Playing payload must not wait on it.
    @MainActor
    private func loadArtwork(for item: PlaybackItem) {
        // **`.remote` is not a dead end and must not be treated as one.** It
        // used to log "left unresolved by the adapter" and give up, on the
        // reasoning that an adapter should have resolved it — which is true of
        // an item that came from a server, and false of the one path that
        // matters here. `PlaybackController.filling(_:from:)` copies the *queue
        // entry's* artwork onto an offline item whose manifest never captured a
        // cover, and a browse entry's artwork is `.remote` by construction. So
        // every track of a downloaded playlist arrived here carrying exactly the
        // case this refused, and the lock screen sat blank while the in-app
        // player — which does resolve `.remote`, in
        // `ServerStore.artworkURL(for:size:)` — showed the cover perfectly.
        // Same reference, two resolvers, only one of them complete.
        // **One reference is not enough, because a cover token can go stale
        // while the track it belongs to is perfectly playable.** Navidrome
        // answers a `getCoverArt.view` it cannot satisfy with **HTTP 200 and a
        // Subsonic error envelope** — 185 bytes of JSON — so the transport looks
        // healthy, `makeArtwork` returns nil, and the lock screen stays blank for
        // the rest of the track with nothing on screen to explain it. That is
        // what a listener hit after their server lost the playlist a download
        // still pointed at: the manifest's `pl-<id>` cover no longer existed.
        //
        // The track's own id is the second thing to try. Subsonic will serve
        // cover art addressed by a media file's id, which resolves to the
        // album's — so a dead playlist cover falls back to the sleeve of
        // whatever is actually playing rather than to nothing.
        let candidates = Self.artworkCandidates(for: item)
        let resolve = resolveArtworkURL
        let fetch = fetchArtworkData

        artworkFetch = Task { @MainActor [weak self] in
            defer { self?.artworkFetch = nil }

            for reference in candidates {
                let url: URL?
                switch reference {
                case let .url(value), let .local(value):
                    url = value
                case .remote:
                    // Asked of the app's own server store, which is the only
                    // thing that knows how to turn a cover token into an
                    // authenticated URL — the token is in a different identifier
                    // space from the item's id and the URL has to carry auth in
                    // its query string.
                    url = await resolve?(reference)
                    if url == nil {
                        PlaybackLog.engine.error("Now Playing artwork could not be resolved")
                    }
                case .none:
                    url = nil
                }
                guard let url else { continue }

                do {
                    let data = try await fetch(url)
                    // **Decoded off the main actor** (1.4, FI3): this task
                    // is the main actor's, and a 1,200 pixel decode on it
                    // was a hitch as each item started. Everything read
                    // below is read after this, the last suspension.
                    guard let artwork = await Self.decodedArtwork(from: data) else {
                        // The server's own words when it has any. "Artwork not
                        // found" is a stale token to go and fix; "decoded to
                        // nothing, 185 bytes" is a mystery to go and measure.
                        let message = Self.serverMessage(in: data) ?? "not an image"
                        PlaybackLog.engine.error(
                            """
                            Now Playing artwork decoded to nothing, \
                            \(data.count, privacy: .public) bytes: \(message, privacy: .private)
                            """
                        )
                        continue
                    }

                    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    // Only attach if the same thing is still playing: by the
                    // item's own name in the dictionary (§3.81), not by its
                    // title, which two tracks of an album can share, the
                    // second then getting the first one's cover.
                    guard info[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String == item.id.description
                    else { return }
                    info[MPMediaItemPropertyArtwork] = artwork
                    if let self { info = self.carryingPosition(info) }
                    NowPlayingTrace.publishing(info, from: "artwork loaded")
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                    // Stamped here, not before the request: a failure has to be
                    // worth retrying on the next update.
                    self?.artworkItem = item.id
                    return
                } catch {
                    // Was `try?`, so a cover that never arrived — the ordinary
                    // case when a car connects before the network is up — looked
                    // exactly like an item that had none. CarPlay draws its whole
                    // background from this, so its absence is the most visible
                    // thing on screen.
                    PlaybackLog.engine.error(
                        "Now Playing artwork failed: \(LogSafe.describe(error), privacy: .public)"
                    )
                    // **No fallback on a thrown request, deliberately.** A
                    // transport failure says the network is unreachable or the
                    // fetch was cancelled because something else is playing now;
                    // neither is improved by asking the same server for a
                    // different URL, and retrying on the next update already
                    // covers the car-connecting-before-the-network case. The
                    // fallback exists for the opposite shape — a request that
                    // succeeded and answered with something that is not an image.
                    return
                }
            }
        }
    }

    /// What to try for an item's cover, best first.
    ///
    /// The fallback is only ever the item's own id, and only when that is not
    /// already what is being asked for — a second identical request would just
    /// fail identically, one round trip later.
    ///
    /// **`.none` still asks nothing.** It is not a reference that failed, it is
    /// the absence of one, and turning it into a request would put a round trip
    /// behind every track that genuinely has no cover. The fallback is for
    /// repairing an answer, not for inventing a question.
    nonisolated static func artworkCandidates(for item: PlaybackItem) -> [ArtworkRef] {
        switch item.artwork {
        case .none:
            return []
        case let .remote(id) where id == item.id:
            return [item.artwork]
        default:
            return [item.artwork, .remote(item.id)]
        }
    }

    /// The message a server put in a body that turned out not to be an image.
    ///
    /// Subsonic reports `getCoverArt` failures **inside a 200 response**, so
    /// there is no status code to branch on and the body is the only evidence
    /// that anything went wrong. Bounded by size because this runs on whatever
    /// arrived, which on a wrong URL could be a whole HTML page.
    nonisolated static func serverMessage(in data: Data) -> String? {
        guard data.count <= 4096,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let response = object["subsonic-response"] as? [String: Any],
              let error = response["error"] as? [String: Any],
              let message = error["message"] as? String
        else { return nil }
        return message
    }

    /// Builds the artwork **outside** any actor.
    ///
    /// This is deliberately `nonisolated`, and it is the whole fix for a crash:
    /// a closure formed inside a `@MainActor` context inherits that isolation,
    /// and `MPMediaItemArtwork` invokes its request handler on a private
    /// background queue. The runtime's isolation check then fails with
    /// `_dispatch_assert_queue_fail` — "Block was expected to execute on queue"
    /// — which is an EXC_BREAKPOINT trap, not a catchable error.
    ///
    /// Forming the closure here means it carries no isolation and can be called
    /// from whichever queue MediaPlayer chooses.
    /// `makeArtwork`, on no actor's thread: the decode is the cost, and the
    /// caller is a main-actor task.
    @concurrent nonisolated private static func decodedArtwork(from data: Data) async -> MPMediaItemArtwork? {
        makeArtwork(from: data)
    }

    nonisolated private static func makeArtwork(from data: Data) -> MPMediaItemArtwork? {
        // Through the thumbnailer, at a size the largest car screen can use,
        // never decoded whole (HS7).
        guard let thumbnail = CoverDecoding.thumbnail(data, maxPixelSize: 1_200),
              let image = Self.platformImage(thumbnail),
              // A zero bounds size makes MPMediaItemArtwork raise an
              // Objective-C exception, which is also uncatchable from Swift.
              image.size.width > 0, image.size.height > 0
        else { return nil }

        return artwork(showing: image, bounds: image.size)
    }

    /// The one place an `MPMediaItemArtwork` is made, and it is `nonisolated`
    /// **on purpose: its handler is called on whatever thread MediaPlayer
    /// likes.** Under Swift 6 a closure written inside a `@MainActor` method
    /// is main-actor isolated, and the runtime checks that on entry with
    /// `dispatch_assert_queue`, which traps. `republishArtwork()` built one
    /// inline, and the app died the moment a car asked for the cover:
    /// `_dispatch_assert_queue_fail`, "Block was expected to execute on queue
    /// [com.apple.main-thread]" (developer's phone, 2026-10-04). Built here,
    /// the handler belongs to no actor and may be called from any thread.
    nonisolated private static func artwork(showing image: PlatformImage, bounds: CGSize) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: bounds) { _ in image }
    }

    @MainActor
    public func clear() {
        artworkFetch?.cancel()
        artworkFetch = nil
        artworkItem = nil
        published = nil
        NowPlayingTrace.publishing(nil, from: "presenter.clear")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        // Stopped rather than paused: there is nothing loaded to resume, and a
        // paused state with no item leaves the car offering a Play button that
        // would have nothing to play.
        publishPlaybackState(.stopped)
    }
}

/// Wires the lock screen and CarPlay transport buttons to the controller.
///
/// Skip intervals differ by kind: podcasts conventionally use 15 seconds back
/// and 30 forward, audiobooks 30 either way, and music gets track skip instead.
@MainActor
public final class RemoteCommandBridge {
    /// Weak on purpose. The controller owns this bridge, so a strong reference
    /// back would form a cycle and no `PlaybackController` would ever
    /// deallocate. That matters more than a normal leak here, because
    /// `MPRemoteCommandCenter` is process-wide: every leaked controller keeps
    /// its handlers registered, so a lock-screen button can end up driving a
    /// controller that is not the one making sound.
    private weak var controller: PlaybackController?
    private var isConfigured = false

    public init(controller: PlaybackController) {
        self.controller = controller
    }

    /// Installs the command handlers. Call once.
    ///
    /// Intervals are not set here: they depend on what is playing, and are
    /// applied by `configure(for:)` each time an item loads.
    public func activate(skipBack: TimeInterval = 15, skipForward: TimeInterval = 30) {
        let centre = MPRemoteCommandCenter.shared()

        NowPlayingTrace.note("remoteCommands.activate(back \(skipBack), forward \(skipForward)), already configured: \(isConfigured)")
        guard !isConfigured else {
            applyIntervals(back: skipBack, forward: skipForward)
            return
        }
        isConfigured = true

        // The command centre is a singleton shared by the whole process, and
        // `addTarget` stacks rather than replaces. Clearing first means a second
        // controller cannot leave the first one's handlers responding.
        for command in [
            centre.playCommand, centre.pauseCommand, centre.togglePlayPauseCommand,
            centre.skipBackwardCommand, centre.skipForwardCommand,
            centre.nextTrackCommand, centre.previousTrackCommand,
            centre.changePlaybackPositionCommand, centre.changePlaybackRateCommand,
            centre.changeShuffleModeCommand, centre.changeRepeatModeCommand
        ] {
            command.removeTarget(nil)
        }
        NowPlayingTrace.note("remoteCommands: every target removed, re-adding")

        // Play and pause are logged in a Release build too, with nothing in
        // them but the fact: whether a car said "play" at all, and whether
        // there was anything loaded to play, is the first question about any
        // report of a drive that started in silence, and no log held it.
        centre.playCommand.addTarget { [weak self] _ in
            NowPlayingTrace.note("remote command received: play")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            let loaded = controller.item != nil
            let handled = controller.remotePlay()
            PlaybackLog.session.info(
                "Remote command: play, loaded: \(loaded, privacy: .public), handled: \(handled, privacy: .public)"
            )
            return handled ? .success : .noActionableNowPlayingItem
        }
        centre.pauseCommand.addTarget { [weak self] _ in
            NowPlayingTrace.note("remote command received: pause")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            PlaybackLog.session.info("Remote command: pause")
            controller.pause()
            return .success
        }
        centre.togglePlayPauseCommand.addTarget { [weak self] _ in
            NowPlayingTrace.note("remote command received: togglePlayPause")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            let loaded = controller.item != nil
            let handled = controller.remoteTogglePlayPause()
            PlaybackLog.session.info(
                "Remote command: togglePlayPause, loaded: \(loaded, privacy: .public), handled: \(handled, privacy: .public)"
            )
            return handled ? .success : .noActionableNowPlayingItem
        }

        centre.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBack)]
        centre.skipBackwardCommand.addTarget { [weak self] event in
            NowPlayingTrace.note("remote command received: skipBackward")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? skipBack
            controller.skip(by: -interval)
            return .success
        }

        centre.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForward)]
        centre.skipForwardCommand.addTarget { [weak self] event in
            NowPlayingTrace.note("remote command received: skipForward")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? skipForward
            controller.skip(by: interval)
            return .success
        }

        centre.nextTrackCommand.addTarget { [weak self] _ in
            NowPlayingTrace.note("remote command received: nextTrack")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            Task { await controller.next() }
            return .success
        }
        centre.previousTrackCommand.addTarget { [weak self] _ in
            NowPlayingTrace.note("remote command received: previousTrack")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            Task { await controller.previous() }
            return .success
        }

        centre.changePlaybackPositionCommand.addTarget { [weak self] event in
            NowPlayingTrace.note("remote command received: changePlaybackPosition")
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            // `.scrubber`: this is the Lock Screen / Control Centre /
            // Dynamic Island scrubber, the one a stray swipe can move.
            // A position within the chapter the scrubber was showing, not
            // within the book.
            controller.seek(toNowPlayingPosition: event.positionTime)
            return .success
        }

        // The rates a rate button offers, which is how CarPlay's is told them
        // ("rates provided by your app", `CPNowPlayingPlaybackRateButton`).
        centre.changePlaybackRateCommand.supportedPlaybackRates = PlaybackSpeed.presets.map {
            NSNumber(value: $0.rawValue)
        }
        centre.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            PlaybackLog.session.info("Remote command: rate \(event.playbackRate, privacy: .public)")
            controller.setSpeed(PlaybackSpeed(Double(event.playbackRate)))
            return .success
        }

        // Shuffle and repeat, the other route a car's buttons may take. The
        // CarPlay buttons also call handlers of their own; which one a head
        // unit uses is logged, because in the simulator on 2026-09-27 neither
        // speed, shuffle nor repeat did anything and the log said nothing.
        centre.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            PlaybackLog.session.info("Remote command: shuffle \(event.shuffleType.rawValue, privacy: .public)")
            controller.setShuffled(event.shuffleType != .off)
            return .success
        }
        centre.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let controller = self?.controller else { return .noActionableNowPlayingItem }
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            PlaybackLog.session.info("Remote command: repeat \(event.repeatType.rawValue, privacy: .public)")
            controller.repeatMode = switch event.repeatType {
            case .off: .off
            case .one: .one
            case .all: .all
            @unknown default: .off
            }
            return .success
        }

        applyIntervals(back: skipBack, forward: skipForward)
    }

    /// Matches the lock-screen controls to what is playing.
    ///
    /// Music gets no skip buttons at all: the lock screen shows track transport
    /// for music, and offering a 30-second jump instead is wrong.
    ///
    /// **The intervals are the listener's, passed in.** This used to set 15
    /// back and 30 forward for a podcast and 30 either way for a book, and the
    /// skip handlers move by whatever interval the system reports back, so the
    /// lock screen, CarPlay's Now Playing and headphone controls ignored
    /// Settings → Listening while the in-app buttons obeyed it.
    public func configure(for kind: MediaKind?, skipBack: TimeInterval, skipForward: TimeInterval) {
        let centre = MPRemoteCommandCenter.shared()
        NowPlayingTrace.note("remoteCommands.configure(for: \(String(describing: kind)), back \(skipBack), forward \(skipForward))")

        // Speed is for spoken word only, the same split the players make;
        // shuffle and repeat are for music only.
        Self.enable(centre.changePlaybackRateCommand, kind?.isSpokenWord == true, name: "changePlaybackRate")
        Self.enable(centre.changeShuffleModeCommand, kind == .music, name: "changeShuffleMode")
        Self.enable(centre.changeRepeatModeCommand, kind == .music, name: "changeRepeatMode")
        if let controller {
            syncModes(shuffled: controller.isShuffled, repeatMode: controller.repeatMode)
        }

        guard let kind, kind.isSpokenWord else {
            Self.enable(centre.skipBackwardCommand, false, name: "skipBackward")
            Self.enable(centre.skipForwardCommand, false, name: "skipForward")
            Self.enable(centre.nextTrackCommand, kind != nil, name: "nextTrack")
            Self.enable(centre.previousTrackCommand, kind != nil, name: "previousTrack")
            return
        }

        Self.enable(centre.nextTrackCommand, false, name: "nextTrack")
        Self.enable(centre.previousTrackCommand, false, name: "previousTrack")
        Self.enable(centre.skipBackwardCommand, true, name: "skipBackward")
        Self.enable(centre.skipForwardCommand, true, name: "skipForward")
        applyIntervals(back: skipBack, forward: skipForward)
    }

    /// Switches a command on or off, **only when that changes it.**
    ///
    /// Every write to a command, even of the value it already has, is passed
    /// on to the car, which redraws its Now Playing buttons for it. This ran
    /// for every command on every track change, and the shuffle and repeat
    /// buttons flashed on each one where Spotify's did not (C9).
    static func enable(_ command: some RemoteCommandSwitch, _ enabled: Bool, name: String) {
        guard command.isEnabled != enabled else { return }
        NowPlayingTrace.note("command \(name).isEnabled -> \(enabled)")
        command.isEnabled = enabled
    }

    /// Tells the system the current shuffle and repeat, which is what a
    /// shuffle or repeat button draws as on or off.
    ///
    /// Each written only when it changed. A car redraws its buttons for every
    /// write, so setting repeat again on a shuffle press, or shuffle again
    /// when the item changed, flickered buttons that had not changed (C9).
    public func syncModes(shuffled: Bool, repeatMode: RepeatMode, caller: String = #function, file: String = #fileID, line: Int = #line) {
        syncModes(shuffled: shuffled, repeatMode: repeatMode, site: NowPlayingTrace.site(caller, file, line))
    }

    public func syncModes(shuffled: Bool, repeatMode: RepeatMode, site: String) {
        let centre = MPRemoteCommandCenter.shared()
        NowPlayingTrace.note("syncModes(shuffled: \(shuffled), repeat: \(repeatMode)) from \(site); current shuffle \(centre.changeShuffleModeCommand.currentShuffleType.rawValue), repeat \(centre.changeRepeatModeCommand.currentRepeatType.rawValue), enabled \(centre.changeShuffleModeCommand.isEnabled)/\(centre.changeRepeatModeCommand.isEnabled)")
        let shuffleType: MPShuffleType = shuffled ? .items : .off
        if centre.changeShuffleModeCommand.currentShuffleType != shuffleType {
            centre.changeShuffleModeCommand.currentShuffleType = shuffleType
            PlaybackLog.session.info("Shuffle state reported: \(shuffled, privacy: .public)")
        }
        let repeatType: MPRepeatType = switch repeatMode {
        case .off: .off
        case .one: .one
        case .all: .all
        }
        if centre.changeRepeatModeCommand.currentRepeatType != repeatType {
            centre.changeRepeatModeCommand.currentRepeatType = repeatType
            PlaybackLog.session.info("Repeat state reported: \(String(describing: repeatMode), privacy: .public)")
        }
    }

    private func applyIntervals(back: TimeInterval, forward: TimeInterval) {
        let centre = MPRemoteCommandCenter.shared()
        // Only when they change, for the same reason as `enable` (C9).
        let backward = [NSNumber(value: back)]
        if centre.skipBackwardCommand.preferredIntervals != backward {
            NowPlayingTrace.note("preferredIntervals back \(back) written")
            centre.skipBackwardCommand.preferredIntervals = backward
        }
        let onward = [NSNumber(value: forward)]
        if centre.skipForwardCommand.preferredIntervals != onward {
            NowPlayingTrace.note("preferredIntervals forward \(forward) written")
            centre.skipForwardCommand.preferredIntervals = onward
        }
    }
}

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage

extension NowPlayingPresenter {
    nonisolated static func platformImage(_ image: CGImage) -> PlatformImage? { UIImage(cgImage: image) }
}
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage

extension NowPlayingPresenter {
    nonisolated static func platformImage(_ image: CGImage) -> PlatformImage? {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
#endif

/// The one property `RemoteCommandBridge.enable` touches, so a test can count
/// writes without the process-wide command centre.
protocol RemoteCommandSwitch: AnyObject {
    var isEnabled: Bool { get set }
}

extension MPRemoteCommand: RemoteCommandSwitch {}

// MARK: - The session's events, from AVAudioSession

public extension AudioSessionControlling {
    @MainActor func observeEvents(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) -> AnyObject? {
        #if os(iOS)
        AudioSessionEvents(handle)
        #else
        nil
        #endif
    }

    var outputName: String? {
        #if os(iOS)
        PlaybackController.outputName(
            of: AVAudioSession.sharedInstance().currentRoute.outputs.map { (type: $0.portType, name: $0.portName) }
        )
        #else
        nil
        #endif
    }

    var phoneSetsVolume: Bool {
        #if os(iOS)
        PlaybackController.phoneSetsVolume(outputs: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
        #else
        true
        #endif
    }
}

#if os(iOS)
/// `AVAudioSession`'s interruption and route-change notifications, for as
/// long as this is held.
///
/// **An interruption silences the player at the system level whether or not
/// this app hears about it**, and once nothing here did: `status` stayed
/// `.playing` through a whole phone call and there was nothing to start audio
/// again once it was over. "It just stops and never comes back." A lost route
/// is the same one step removed: the system silences it without an
/// interruption, `status` kept saying `.playing`, and that stale `true` is what
/// `AutoResume` read as "already playing" the next time the car reappeared.
/// Both are registered with `queue: .main`, so `assumeIsolated` states a
/// fact.
@MainActor
final class AudioSessionEvents {
    private var observers: [NSObjectProtocol] = []

    init(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) {
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            let shouldResume = rawOptions.map {
                AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume)
            } ?? false
            MainActor.assumeIsolated {
                switch rawType {
                case AVAudioSession.InterruptionType.began.rawValue:
                    handle(.interruptionBegan)
                case AVAudioSession.InterruptionType.ended.rawValue:
                    handle(.interruptionEnded(shouldResume: shouldResume))
                default:
                    break
                }
            }
        })

        // `.categoryChange` fires constantly as this app configures its own
        // session; only the device going away is a lost route.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                handle(.routeChanged(deviceLost: raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue))
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { handle(.mediaServicesReset) }
        })
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

extension PlaybackController {
    /// Whether the phone's volume is the volume the listener hears.
    ///
    /// **Not through CarPlay**: the car owns the volume there, and
    /// `MPVolumeView` hides its slider for that route. The player's volume row
    /// is that view between two speaker symbols, so in a car it was the two
    /// symbols with nothing between them, which looked like a control nobody
    /// had built (the developer's phone, 2026-10-04, out [CarAudio]).
    nonisolated static func phoneSetsVolume(outputs: [AVAudioSession.Port]) -> Bool {
        !outputs.contains(.carAudio)
    }

    /// The name of where the audio comes out, for the Output sheet (1.4).
    ///
    /// The phone's own speaker and earpiece have none: the sheet's row is
    /// already headed "This iPhone", and "Speaker" under it said nothing.
    /// Anything else is named as the system names it, in the system's
    /// language ("Jo's AirPods", "Kitchen").
    nonisolated static func outputName(of outputs: [(type: AVAudioSession.Port, name: String)]) -> String? {
        outputs.first { output in
            output.type != .builtInSpeaker && output.type != .builtInReceiver && !output.name.isEmpty
        }?.name
    }
}
#endif

extension RemoteCommandBridge: RemoteCommandsControlling {
    public func activate() {
        activate(skipBack: 15, skipForward: 30)
    }
}

// MARK: - The trace of what is published to MediaPlayer

extension NowPlayingTrace {
    // MARK: - Now Playing info

    #if DEBUG
    /// The last dictionary published, to say what each publish changed.
    @MainActor fileprivate static var lastInfo: [String: Any]?
    #endif

    /// Logs a publish of `nowPlayingInfo`: every key that changed, with old and
    /// new values, and whether the artwork is a new object.
    @MainActor
    static func publishing(_ info: [String: Any]?, from site: String) {
        #if DEBUG
        defer { lastInfo = info }
        guard let info else {
            note("nowPlayingInfo = nil from \(site)")
            return
        }
        guard let old = lastInfo else {
            note("nowPlayingInfo first publish from \(site): \(describe(info))")
            return
        }
        var changes: [String] = []
        for key in Set(old.keys).union(info.keys).sorted() {
            let before = old[key].map(render) ?? "absent"
            let after = info[key].map(render) ?? "absent"
            if before != after { changes.append("\(short(key)) \(before) -> \(after)") }
        }
        note("nowPlayingInfo publish from \(site): \(changes.isEmpty ? "no changes (identical dictionary written again)" : changes.joined(separator: "; "))")
        #endif
    }

    @MainActor
    static func playbackState(_ state: MPNowPlayingPlaybackState, skipped: Bool) {
        #if DEBUG
        let name = switch state {
        case .playing: "playing"
        case .paused: "paused"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        case .unknown: "unknown"
        @unknown default: "raw \(state.rawValue)"
        }
        note("playbackState \(name)\(skipped ? " (unchanged, not written)" : " written")")
        #endif
    }

    #if DEBUG
    fileprivate static func describe(_ info: [String: Any]) -> String {
        info.keys.sorted().map { "\(short($0))=\(render(info[$0]!))" }.joined(separator: ", ")
    }

    fileprivate static func render(_ value: Any) -> String {
        if let artwork = value as? MPMediaItemArtwork {
            return "artwork#\(String(UInt(bitPattern: ObjectIdentifier(artwork).hashValue), radix: 16))"
        }
        if let number = value as? NSNumber { return number.stringValue }
        if let string = value as? String { return "\"\(string.prefix(40))\"" }
        return String(describing: value).prefix(60).description
    }

    fileprivate static func short(_ key: String) -> String {
        key.replacingOccurrences(of: "MPNowPlayingInfoProperty", with: "")
            .replacingOccurrences(of: "MPMediaItemProperty", with: "")
    }
    #endif
}
#endif
