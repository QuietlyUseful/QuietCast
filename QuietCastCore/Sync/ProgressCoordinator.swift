import Foundation
import Observation

/// Keeps playback positions consistent between this device and the servers.
///
/// Three rules, taken from the plan and worth restating because everything here
/// follows from them:
///
/// 1. **Local wins during playback.** A remote value must never rewind
///    something that is currently playing.
/// 2. **The outbox is durable.** A position recorded offline survives until it
///    can be sent. Listening on a plane must not lose your place.
/// 3. **Last-write-wins by timestamp**, matching Audiobookshelf's own model.
///
/// Music is deliberately local-only: Subsonic has no per-track resume position,
/// so queueing music positions for push would build an outbox that can never
/// drain. See `ServerCapabilities.resumePositionIsShared(for:)`.
@Observable
@MainActor
public final class ProgressCoordinator {

    @ObservationIgnored private let store: ProgressStore
    @ObservationIgnored private var serversByKind: [MediaKind: any MediaServer] = [:]
    @ObservationIgnored private var capabilitiesByKind: [MediaKind: ServerCapabilities] = [:]
    /// The item currently playing, which remote values must not disturb.
    @ObservationIgnored private var activeItem: MediaID?
    /// The timer waiting to flush. **Only ever the wait**: the send it leads
    /// to runs in a task of its own (`sending`), so replacing the timer cannot
    /// cancel a request that is already on its way.
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// The send in flight, with any asked for since queued behind it.
    @ObservationIgnored private var sending: Task<Bool, Never>?
    /// When the scheduled flush is due, so a later one does not replace it.
    @ObservationIgnored private var flushDeadline: Date?
    /// How long the last failed push waited before being retried, or `nil` once
    /// a push succeeds.
    @ObservationIgnored private var flushBackoff: TimeInterval?
    /// How long a position waits before being sent.
    ///
    /// Longer than the ten seconds between durable ticks, so several positions
    /// ride on one request, and short enough that picking a book up on another
    /// device loses at most this much.
    public nonisolated static let flushInterval: TimeInterval = 15
    /// When the whole progress list was last pulled.
    ///
    /// One `GET /api/me` returns every position, so pulling again for each item
    /// as it starts is pure repetition — the logs showed six identical requests
    /// in a row while starting two books.
    @ObservationIgnored private var lastPull: Date?
    @ObservationIgnored private static let pullInterval: TimeInterval = 30
    /// The pull in flight, so several screens asking at once share one request
    /// and none of them can cancel it for the others.
    @ObservationIgnored private var pullTask: Task<Void, Never>?

    /// Positions known locally, for showing progress in the library.
    public private(set) var knownProgress: [MediaID: LocalProgress] = [:]

    /// When positions were last read from or sent to a server, this launch.
    public private(set) var lastSync: Date?

    /// Places heard here that a server has not been told about yet.
    public func waitingToSend() async -> Int {
        await lastRecord?.value
        return await store.pending().count
    }

    public init(store: ProgressStore = ProgressStore()) {
        self.store = store
    }

    /// Fills `knownProgress` from disk, without touching the network.
    ///
    /// `knownProgress` was only ever written by `refreshAll`, at the end of a
    /// server pull — so until a server answered, every screen that reads it saw
    /// nothing. On the phone that is invisible, because Home is waiting on the
    /// server anyway. In the car it was the whole problem: *Resume* is the
    /// screen a drive starts with, and it could not be drawn until two
    /// authentications and a `GET /api/me` had completed.
    ///
    /// Positions have been on disk since the moment they were recorded. This
    /// just reads them.
    /// Re-files positions saved under a server identity that no longer exists.
    ///
    /// Passed straight through to the store, which owns the file. Here rather
    /// than exposing `store` because nothing outside this type has ever needed
    /// it, and the coordinator's whole job is being the one place that decides
    /// what a position means. Must run **before** `loadLocalPositions`, or
    /// `knownProgress` caches the old keys for the rest of the launch.
    /// See `DownloadStore.adoptOrphanedServerIdentities` and §3.53.
    public func adoptOrphanedServerIdentities(
        knownServerIDs: Set<UUID>,
        currentByKind: [MediaKind: UUID]
    ) async {
        await store.adoptOrphanedServerIdentities(
            knownServerIDs: knownServerIDs,
            currentByKind: currentByKind
        )
    }

    public func loadLocalPositions() async {
        await loadFinishRules()
        let stored = await store.all()
        guard !stored.isEmpty else { return }
        var merged = knownProgress
        for entry in stored where merged[entry.id] == nil {
            merged[entry.id] = entry
        }
        knownProgress = merged
    }

    public func attach(servers: [MediaKind: any MediaServer]) async {
        serversByKind = servers
        for (kind, server) in servers {
            capabilitiesByKind[kind] = await server.capabilities
        }
        await refreshFinishRules()
    }

    /// Asks each server when it considers something finished, and stores the
    /// answer.
    ///
    /// Failing is not an error: the rule already on disk still applies, and a
    /// listener offline for a week should keep agreeing with their server
    /// rather than reverting to a default.
    private func refreshFinishRules() async {
        var rules: [MediaKind: FinishRule] = [:]
        // **One ask per server, not per kind.** `serversByKind` is keyed by
        // media kind and `ServerKind.providedKinds` gives Audiobookshelf two of
        // them, so `.audiobook` and `.podcast` are the *same actor* under two
        // keys — and this loop asked it twice. `finishRules()` deliberately
        // refuses to serve from its cache (its callers are the two moments the
        // answer could have changed), so both asks were a real
        // `GET /api/libraries`, plus a per-library item count each where an
        // account has more than one library of a kind. Every reconnection paid
        // it: five of them in one launch's device log. The rules come back
        // keyed by kind regardless, so asking once loses nothing.
        for server in Self.distinct(serversByKind) {
            guard let fetched = try? await server.finishRules() else { continue }
            rules.merge(fetched) { current, _ in current }
        }
        guard !rules.isEmpty else { return }
        await store.setFinishRules(rules)
        await loadFinishRules()
    }

    /// The store's rules, copied here so a screen can ask synchronously.
    private func loadFinishRules() async {
        var rules: [MediaKind: FinishRule] = [:]
        for kind in MediaKind.allCases where kind.resumesPosition {
            rules[kind] = await store.finishRule(for: kind)
        }
        finishRules = rules
    }

    /// When each kind counts as finished, as the server says: the store's
    /// rule, never a second copy of it.
    public private(set) var finishRules: [MediaKind: FinishRule] = [:]

    /// Whether `position` of `duration` is finished for `id`'s kind, by the
    /// server's rule. The spoken player's Mark played button asked a
    /// hard-coded five seconds, while the store used the server's ten by
    /// default: between the two, the book was finished and the button still
    /// offered "Mark played" (§3.44's two copies of a decision, 2026-10-17).
    public func isFinished(_ id: MediaID, position: TimeInterval, duration: TimeInterval) -> Bool {
        (finishRules[id.kind] ?? .audiobookshelfDefault).isFinished(position: position, duration: duration)
    }

    /// One entry per underlying connection, in a stable order.
    ///
    /// Keyed on `descriptor.id`, which is the library's identity rather than
    /// the object's — see §3.53. Sorted so a run is reproducible and a test can
    /// assert on it; a dictionary's iteration order is not.
    static func distinct(_ servers: [MediaKind: any MediaServer]) -> [any MediaServer] {
        var seen: Set<UUID> = []
        return servers
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map(\.value)
            .filter { seen.insert($0.descriptor.id).inserted }
    }

    /// Whether a server will store positions for this kind.
    ///
    /// Answered from the kind alone rather than a connected server, so a
    /// position recorded offline is still marked as owed and reaches the server
    /// once there is a connection. Asking a live capability here meant listening
    /// to a downloaded episode on a plane recorded the position locally and then
    /// never sent it.
    private func syncs(_ kind: MediaKind) -> Bool {
        ServerCapabilities.syncsResumePosition(for: kind)
    }

    // MARK: - Starting playback

    /// Where to start playing, having asked the server first.
    ///
    /// The remote value is fetched before deciding, because the common case this
    /// exists for is picking up a book on the phone that was being listened to
    /// somewhere else. If the server cannot be reached, the local position is
    /// used rather than starting over.
    public func startPosition(for id: MediaID) async -> TimeInterval {
        guard id.kind.resumesPosition else { return 0 }

        // Not again straight after one that got no answer (§3.91): with the
        // server out of reach every start waited the whole budget, three
        // seconds of silence before each downloaded book or episode.
        if syncs(id.kind), Self.shouldPull(lastPull: lastPull),
           !Self.pulledInVainRecently(lastFailure: lastPullFailure) {
            await pullRemote(for: id, within: Self.resumePullBudget)
        }

        let local = await store.progress(for: id)
        let position = ResumePolicy.startPosition(for: local, kind: id.kind)

        if position > 0 {
            ServerLog.library.info(
                "Resuming \(id.kind.rawValue, privacy: .public) at \(Int(saturating: position), privacy: .public)s"
            )
        }
        return position
    }

    /// When a pull made for a start last went unanswered.
    @ObservationIgnored private var lastPullFailure: Date?
    /// How long an unanswered pull stands in for the next one.
    nonisolated static let failedPullCooldown: TimeInterval = 60

    nonisolated static func pulledInVainRecently(lastFailure: Date?, now: Date = Date()) -> Bool {
        guard let lastFailure else { return false }
        return now.timeIntervalSince(lastFailure) < failedPullCooldown
    }

    static func shouldPull(lastPull: Date?, now: Date = Date()) -> Bool {
        guard let lastPull else { return true }
        return now.timeIntervalSince(lastPull) > pullInterval
    }

    /// The longest playback will wait on a server before starting anyway.
    ///
    /// The HTTP client sets `waitsForConnectivity`, which is right for a browse
    /// — a request made as the phone comes back onto wifi should wait rather
    /// than fail — and wrong here. It means a request made with **no** route to
    /// the server does not fail fast; it waits, up to the 120-second resource
    /// timeout. That sits directly in front of playback, so tapping a downloaded
    /// book on a plane could leave the screen silent for two minutes before
    /// starting from a position that was on disk the whole time.
    ///
    /// Three seconds is longer than a home server on the same network needs and
    /// short enough not to read as a hang. Missing it costs only another
    /// device's newer position, and the next pull will bring that in.
    private nonisolated static let resumePullBudget: TimeInterval = 3

    /// Fetches remote positions, giving up after `budget` so playback is never
    /// held behind a server that is not answering.
    private func pullRemote(for id: MediaID, within budget: TimeInterval) async {
        let pull = Task { [weak self] in await self?.pullRemote(for: id) }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(budget))
            // `URLSession`'s async methods honour cancellation, so this ends the
            // request rather than merely abandoning its result.
            pull.cancel()
        }
        await pull.value
        deadline.cancel()
    }

    private func pullRemote(for id: MediaID) async {
        guard let server = serversByKind[id.kind] else { return }
        do {
            let remote = try await server.fetchProgress(since: nil)
            lastPull = Date()
            lastPullFailure = nil
            var moved: Set<MediaID> = []
            for entry in remote where takesRemote(entry.id) {
                if await owesItsOwnPlace(entry.id) { continue }
                let before = knownProgress[entry.id]
                if await store.merge(entry) {
                    knownProgress[entry.id] = await store.progress(for: entry.id)
                    if Self.isAnotherPlace(entry, than: before) { moved.insert(entry.id) }
                }
            }
            tellCue(of: moved)
        } catch {
            // Offline is not an error here — the local position still applies.
            lastPullFailure = Date()
            ServerLog.library.debug(
                "Progress pull failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    // MARK: - Recording

    /// The newest position on its way into the store, which a flush waits for.
    @ObservationIgnored private var lastRecord: Task<Void, Never>?

    /// Whether the active item is loaded without being listened to: a cue.
    /// Asked at the moment of each merge, of whoever holds the player.
    @ObservationIgnored public var activeItemIsOnlyCued: @MainActor () -> Bool = { false }

    /// Whether the active item is loaded and paused: listened to here, but
    /// not at this moment. `PlaybackController.isPaused`, wired in
    /// `AppServices`.
    @ObservationIgnored public var activeItemIsPaused: @MainActor () -> Bool = { false }

    /// The server held another place for the item that is cued or paused,
    /// and it has been taken: the player is in the wrong place now.
    @ObservationIgnored public var onCueOutdated: (@MainActor (MediaID) -> Void)?

    /// Whether a server's record for this item may replace the phone's.
    ///
    /// **Not for what is playing**: the player is ahead of anything a server
    /// can say, and a merge would rewind it. **But a cue is not listening**
    /// (§3.108). The app cues the last book at launch from its own record,
    /// before any server is attached, and every pull after that left the
    /// loaded item out: a place reached on another device never arrived,
    /// Play started from the old one, and the first position reported wrote
    /// the old place over the newer one on the server.
    ///
    /// **Nor is a pause** (the developer's decision, 2026-12-26, §3.109): a
    /// book paused on the phone and left loaded, then listened to on
    /// another device, carried on from the phone's old place for the same
    /// reason. See `owesItsOwnPlace` and `isAnotherPlace` for what keeps
    /// that from moving a listener who has gone nowhere.
    private func takesRemote(_ id: MediaID) -> Bool {
        id != activeItem || activeItemIsOnlyCued() || activeItemIsPaused()
    }

    /// Whether the phone holds a place for the paused item that no server
    /// has been sent. Then the phone knows better, whatever the dates say:
    /// the server stamps a record when it arrives, by its own clock, so an
    /// older place can carry a later date than the one the listener paused
    /// at a moment ago with no signal. Only for what was listened to here;
    /// a cue has reported nothing and owes nothing.
    private func owesItsOwnPlace(_ id: MediaID) async -> Bool {
        guard id == activeItem, activeItemIsPaused(), !activeItemIsOnlyCued() else { return false }
        return await store.pending().contains { $0.id == id }
    }

    /// Whether the server's record is somewhere other than the phone's was.
    ///
    /// **The server's echo of the phone's own pause is not another place.**
    /// It comes back with the same position and a later date, is merged as
    /// newer, and would move the player to `ResumePolicy.startPosition` of
    /// it: the same place less the rewind for however long ago that was. A
    /// listener who paused for lunch would be put back thirty seconds by
    /// the next pull.
    static func isAnotherPlace(_ remote: RemoteProgress, than local: LocalProgress?) -> Bool {
        guard let local else { return true }
        return local.isFinished != remote.isFinished || abs(local.position - remote.position) >= 1
    }

    /// Says so when what a pull moved is the item now cued or paused. Asked
    /// at the end of the pull, not at each merge: the cue may have been
    /// made, from the older record, while the answer was on its way.
    private func tellCue(of moved: Set<MediaID>) {
        guard let activeItem, moved.contains(activeItem), activeItemIsOnlyCued() || activeItemIsPaused() else { return }
        onCueOutdated?(activeItem)
    }

    public func beginPlayback(of id: MediaID) {
        if let previous = activeItem, previous != id { endListening(to: previous) }
        activeItem = id
    }

    public func endPlayback() {
        if let previous = activeItem { endListening(to: previous) }
        activeItem = nil
        scheduleFlush(after: 0)
    }

    /// Tells the item's server that playback of it has ended, after the last
    /// position has gone, so a listening session closes with everything it
    /// counted (pre-submission hardening C2).
    private func endListening(to id: MediaID) {
        guard let server = serversByKind[id.kind], server.id == id.serverID else { return }
        Task {
            await flush()
            await server.endListening(for: id)
        }
    }

    /// Records a position observed during playback.
    ///
    /// Called from `PlaybackController.onDurablePosition`, so roughly every ten
    /// seconds and on every pause, seek and stop.
    public func record(_ id: MediaID, position: TimeInterval, duration: TimeInterval) {
        guard id.kind.resumesPosition else { return }

        lastRecord = Task {
            await store.record(
                id,
                position: position,
                duration: duration > 0 ? duration : nil,
                needsPush: syncs(id.kind)
            )
            knownProgress[id] = await store.progress(for: id)
        }
        scheduleFlush(after: Self.flushInterval)
    }

    /// Marks something played or unplayed without playing it.
    ///
    /// Podcast listeners need this constantly — an episode you decided to skip
    /// should not sit in Continue listening forever.
    public func setFinished(_ finished: Bool, for id: MediaID, duration: TimeInterval?) async {
        await store.record(
            id,
            position: finished ? (duration ?? 0) : 0,
            duration: duration,
            isFinished: finished,
            needsPush: syncs(id.kind)
        )
        knownProgress[id] = await store.progress(for: id)

        // **Sent now, but not awaited.** This is the one progress change with no
        // playback behind it to send it later, so it goes straight out rather
        // than waiting for the next tick or for the app to be backgrounded.
        //
        // Unstructured because `flush` can take a long time to fail: the HTTP
        // client sets `waitsForConnectivity`, so an offline push does not
        // return an error, it *waits* — up to the 120-second resource timeout.
        // Awaiting it here left every caller's "Marked as played" toast
        // two minutes behind the tap that earned it, on exactly the offline
        // device where marking a downloaded episode played is most likely.
        // Detached from the caller, the wait becomes a feature: the request
        // completes the moment the network comes back.
        Task { [weak self] in await self?.flush() }
    }

    // MARK: - Flushing

    /// Sends everything owed, coalescing rapid calls.
    ///
    /// Throttled rather than debounced, and the distinction is the whole bug this
    /// method once had. A debounce re-arms its timer on every call, so it only
    /// fires once the calls *stop*. Positions arrive every ten seconds while
    /// audio plays and the delay here is fifteen, which meant the timer was
    /// always replaced before it could fire: **nothing was ever pushed while
    /// anything was playing.** The only flush that ever ran was the one the app
    /// does on its way to the background — so a podcast listened to for half an
    /// hour with the phone already in a pocket left the server stuck at whatever
    /// position it held when the screen last went off.
    ///
    /// So a flush already due is left alone and the newer position rides along
    /// with it, giving one push per `flushInterval` for as long as playback
    /// continues. A shorter deadline still pre-empts a longer one, which is what
    /// makes `endPlayback`'s immediate flush immediate.
    private func scheduleFlush(after delay: TimeInterval, now: Date = Date()) {
        guard Self.shouldReschedule(pending: flushDeadline, delay: delay, now: now) else { return }

        flushTask?.cancel()
        flushDeadline = now.addingTimeInterval(delay)
        flushTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }
            await self?.flush()
        }
    }

    /// Whether a flush scheduled for `pending` should be replaced by one due
    /// after `delay`.
    ///
    /// Pulled out so the rule can be tested without a clock: the failure it
    /// guards against is invisible in any test that does not run for longer than
    /// the interval itself. `scheduleFlush` calls this rather than repeating the
    /// comparison, so the tested rule and the live one cannot come apart.
    ///
    /// A deadline in the past counts as none. It should not be reachable — the
    /// task clears it as it fires — but the cost of being wrong is that flushing
    /// stops for ever, which is the exact failure this whole method exists to
    /// have fixed. Not worth being clever about.
    nonisolated static func shouldReschedule(
        pending: Date?,
        delay: TimeInterval,
        now: Date = Date()
    ) -> Bool {
        guard let pending, pending > now else { return true }
        return pending > now.addingTimeInterval(delay)
    }

    /// Drains the outbox. Safe to call at any time; a failure leaves entries
    /// queued for the next attempt.
    ///
    /// **One send at a time, in the order asked for, and none of them
    /// cancelled by its caller.** Two faults read off a phone after a day in a
    /// car (2026-12-27, §3.113):
    ///
    /// - The timer in `scheduleFlush` called this directly, and the next
    ///   position, ten seconds after the last, replaced the timer by
    ///   cancelling it. `flushDeadline` is cleared as a send starts, so the
    ///   replacement always went ahead, and what it cancelled was the request.
    ///   A send therefore had five seconds. On a weak signal that is less than
    ///   one QUIC handshake, and each cancellation threw the half-made
    ///   connection away: 82 saves cancelled in a day, with spells of eleven
    ///   minutes in which nothing reached the server.
    /// - Sends from different callers overlapped, and a server keeps whichever
    ///   arrives last: a slow older place could land on a newer one.
    ///
    /// So the send runs in a task of its own, which nothing holds a handle to
    /// cancel, behind whatever was already sending.
    ///
    /// - Returns: `false` when something a server should have was not sent.
    @discardableResult
    public func flush() async -> Bool {
        let previous = sending
        let task = Task { [weak self] () -> Bool in
            _ = await previous?.value
            return await self?.send() ?? true
        }
        sending = task
        let sent = await task.value
        if sending == task { sending = nil }
        return sent
    }

    /// How long `flushBeforeSuspension` waits before its second try.
    public nonisolated static let secondTryDelay: Duration = .seconds(2)

    /// Sends what is owed when the app is about to be suspended: a pause or a
    /// finish with no window.
    ///
    /// **Once more if the first try fails**, because nothing else will come
    /// back for it: the retry `send` schedules is a timer, and a suspended app
    /// runs no timers. The phone's last place of a drive was refused as the
    /// car disconnected and the network changed under the request
    /// ("connection lost"), and two hours later the server was still 2 minutes
    /// 36 seconds behind it. A second request two seconds on goes by the new
    /// network.
    public func flushBeforeSuspension(secondTryAfter delay: Duration = secondTryDelay) async {
        if await flush() { return }
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        await flush()
    }

    private func send() async -> Bool {
        // Cleared first, so a position recorded while this request is in flight
        // arms a new timer rather than assuming the one it is riding on will
        // still pick it up.
        flushDeadline = nil
        // So that a flush asked for straight after a position sends that one.
        await lastRecord?.value

        let owed = await store.pending()
        guard !owed.isEmpty else { return true }

        var pushed: [LocalProgress] = []
        var failed = false
        for (kind, server) in serversByKind {
            let forServer = owed.filter { $0.id.kind == kind && $0.id.serverID == server.id }
            guard !forServer.isEmpty else { continue }

            do {
                try await server.pushProgress(forServer)
                pushed += forServer
            } catch {
                failed = true
                ServerLog.library.debug(
                    "Progress push failed, staying queued: \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }

        if !pushed.isEmpty {
            await store.markPushed(pushed)
            lastSync = Date()
            ServerLog.library.info("Pushed \(pushed.count, privacy: .public) progress update(s)")
        }

        if failed {
            // **Something has to come back for it.** Every other route into
            // this method is a side effect of something the listener does —
            // playing, stopping, backgrounding the app, opening Home. Marking
            // an episode played and putting the phone down is none of those, so
            // a failed push had nothing scheduled behind it and the mark sat
            // locally until the next launch, disagreeing with the server the
            // whole time.
            flushBackoff = Self.nextBackoff(after: flushBackoff)
            scheduleFlush(after: flushBackoff ?? Self.firstRetryDelay)
        } else {
            flushBackoff = nil
        }
        return !failed
    }

    /// How long to wait before retrying a push that failed.
    ///
    /// Doubling, and capped, because the common cause is being somewhere with
    /// no signal — which can last hours, and should not cost a request a minute
    /// for all of them. Anything the listener does that reaches `flush`
    /// directly still pre-empts this, so coming back into range is not gated on
    /// the timer expiring.
    nonisolated static func nextBackoff(after current: TimeInterval?) -> TimeInterval {
        guard let current else { return firstRetryDelay }
        return min(maxRetryDelay, current * 2)
    }

    nonisolated static let firstRetryDelay: TimeInterval = 30
    nonisolated static let maxRetryDelay: TimeInterval = 300

    /// Warms the local cache so the library can show progress without waiting.
    /// - Parameter force: bypasses the throttle, for pull-to-refresh.
    public func refreshAll(force: Bool = false) async {
        // **Send before receiving, and before the throttle.**
        //
        // A position taken while the server was unreachable — a downloaded
        // episode listened to on a walk, which is what downloads are *for* —
        // sits in the outbox until something drains it. Nothing did: the app
        // pushes on its way to the background and on stopping, and neither
        // happens when you come home and open it. Every other route into this
        // class is a pull.
        //
        // Worse than late, pulling first is unsafe. `merge` accepts any remote
        // value with a newer timestamp *and clears the outbox flag along with
        // it*, so a server that has since touched the record can discard the
        // very position that was never sent. Pushing first means the server has
        // heard the local value before it gets to answer with an older one.
        //
        // Above the throttle because the throttle is about not repeating one
        // `GET /api/me`; it has nothing to say about an outbox that is owed.
        // `flush` returns without touching the network when nothing is owed.
        await flush()

        // A pull-to-refresh is the listener asking for everything to be
        // reconciled, and the finish threshold is part of "everything" — it is
        // otherwise read once at connect, so changing it in Audiobookshelf
        // would not reach the app until the next launch. Not on the unforced
        // path: that one runs on every foreground and every screen appearing,
        // and the setting does not change that often.
        if force { await refreshFinishRules() }

        // Callers are SwiftUI `.task`s, and a `.task` is cancelled when the view
        // that owns it changes — including when *this* store's own output is
        // what changed it. The pull therefore runs in a task of its own:
        // unstructured, so a caller going away cannot cancel a request that
        // other screens are also waiting on. Without this, `GET /api/me` was
        // cancelled mid-flight at launch and every later attempt was throttled
        // out, leaving Home with no positions at all.
        if let pullTask {
            await pullTask.value
            guard force else { return }
        }
        // Several screens ask for this on appear, and one GET /api/me already
        // carries every position — so without a throttle the logs fill with
        // identical requests seconds apart.
        guard force || Self.shouldPull(lastPull: lastPull) else { return }

        let task = Task { [weak self] in await self?.performPull() ?? () }
        pullTask = task
        await task.value
        pullTask = nil
    }

    private func performPull() async {
        // Built whole and assigned once. Writing each entry as it arrived
        // published a change per position, and every one of those tore down and
        // restarted the view tasks watching it — cancelling their own in-flight
        // requests. Three positions meant three cancelled item lookups and an
        // empty shelf.
        var updated = knownProgress
        var fetched = 0
        var succeeded = false

        // **By server, not by kind.** `serversByKind` maps every kind to the
        // server that provides it, and Audiobookshelf provides two — books and
        // podcasts. `fetchProgress` is not scoped by kind: it is one
        // `GET /api/me` returning every position on the account, with the kind
        // derived per entry. Iterating kinds therefore asked the *same server*
        // for the *same whole payload* twice, one request after the other, and
        // merged all of it twice.
        //
        // That ran at launch, on every foreground, and on every CarPlay
        // connection — the paths that were already too slow.
        var moved: Set<MediaID> = []
        var seen: Set<UUID> = []
        let sources = serversByKind
            .filter { syncs($0.key) }
            .values
            .filter { seen.insert($0.descriptor.id).inserted }

        // Nothing to ask yet. Several screens call `refreshAll` on appear and
        // the first of them beats `serversDidChange`, so at launch this ran
        // three or four times over an empty map — no request, no change, and a
        // "Progress pull: 0 fetched, 0 known" line each time that reads in a
        // device log exactly like a server answering with nothing. Returning
        // before the log leaves `lastPull` unstamped, which is what keeps the
        // real pull from being throttled out once a server does attach.
        guard !sources.isEmpty else { return }

        for server in sources {
            do {
                let remote = try await server.fetchProgress(since: nil)
                fetched += remote.count
                succeeded = true
                for entry in remote where takesRemote(entry.id) {
                    if await owesItsOwnPlace(entry.id) { continue }
                    // `knownProgress` is not replaced until the loop is over,
                    // so this is the phone's record as the pull found it.
                    if await store.merge(entry), Self.isAnotherPlace(entry, than: knownProgress[entry.id]) {
                        moved.insert(entry.id)
                    }
                    updated[entry.id] = await store.progress(for: entry.id)
                }
            } catch {
                // Was `try?`, so a server refusing or a response failing to
                // decode looked exactly like a server with nothing to report.
                ServerLog.library.error(
                    "Progress pull from \(server.descriptor.kind.rawValue, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }

        knownProgress = updated
        // After `knownProgress`, which is where its new place is read from.
        tellCue(of: moved)
        // Only once a server actually answered. Stamping it up front — or after
        // a round where every server failed — meant a pull that was cancelled
        // silenced the next thirty seconds of attempts, which is precisely how
        // Home came up empty and stayed empty until someone pulled to refresh.
        if succeeded {
            lastPull = Date()
            lastSync = lastPull
        }
        ServerLog.library.info(
            "Progress pull: \(fetched, privacy: .public) fetched, \(self.knownProgress.count, privacy: .public) known"
        )
    }

    public func progress(for id: MediaID) -> LocalProgress? {
        knownProgress[id]
    }

    /// Changes whenever a resumable position does.
    ///
    /// Home's resume shelf was keyed on `knownProgress.count`, which only
    /// notices items appearing and disappearing. A position moving, or one item
    /// finishing as another starts, left the count alone and the shelf stale.
    ///
    /// Deliberately blind to how far through something is. A position moves
    /// every ten seconds while anything plays, and including it rebuilt the
    /// shelf — and restarted the view task holding it — six times a minute. What
    /// the shelf actually shows only changes when an item joins it, leaves it,
    /// or is finished.
    ///
    /// XOR so the order the dictionary iterates in does not matter, and no sort
    /// is needed on a value read during view updates. `Hasher`'s per-process
    /// seed is fine here and *only* here: this is compared with itself within
    /// one launch and never written down.
    public var resumeSignature: Int {
        knownProgress.reduce(into: 0) { signature, item in
            guard item.key.kind.resumesPosition, !item.value.isFinished else { return }
            var hasher = Hasher()
            hasher.combine(item.key)
            signature ^= hasher.finalize()
        }
    }
}
