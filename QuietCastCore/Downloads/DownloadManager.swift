import Foundation
import Observation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Fetches downloads and keeps their manifests current.
///
/// Uses a background transfer engine (`TransferEngine`: a background
/// `URLSession` on Apple platforms), so a book keeps downloading after the app
/// is suspended and finishes even if it is never reopened — which is the whole
/// point for a twelve-hour audiobook over a home connection.
///
/// Requests come from the adapters rather than being built here, because only
/// they know how to authenticate: Subsonic signs a query string, Audiobookshelf
/// issues per-session URLs.
@Observable
@MainActor
public final class DownloadManager: NSObject {

    /// The one instance the app uses.
    ///
    /// A background `URLSession` is keyed by its identifier, and asking for a
    /// second with the same one hands back the **first** — same object, and the
    /// second configuration silently discarded (`DownloadCellularPreferenceTests`).
    /// So a second manager does not get a session of its own; it gets this
    /// one's, wired to whichever delegate won. SwiftUI can evaluate a `@State`
    /// initialiser more than once, so the session cannot be owned by a view's
    /// state.
    public static let shared = DownloadManager()

    public private(set) var manifests: [DownloadManifest] = []
    /// Total bytes across every completed download.
    public private(set) var bytesOnDisk: Int64 = 0
    /// Audio on disk that no manifest can address — see `DownloadStore`.
    public private(set) var orphanedBytes: Int64 = 0

    @ObservationIgnored private let store: DownloadStore
    @ObservationIgnored private var serversByKind: [MediaKind: any MediaServer] = [:]
    @ObservationIgnored private(set) var engine: (any TransferEngine)!
    /// Maps a live task to the part it is fetching.
    @ObservationIgnored private var inFlight: [Int: (id: MediaID, partIndex: Int)] = [:]
    /// Tasks `remove(_:)` cancelled because their download was deleted. Their
    /// callbacks still arrive, and without this read as tasks nothing had
    /// adopted.
    @ObservationIgnored private var removedTaskIDs: Set<Int> = []
    /// Parts whose task is being created right now, keyed by `taskDescription`.
    ///
    /// `inFlight` cannot answer "is this part already being fetched?" on its
    /// own: a part is absent from it for the whole of `server.downloadRequest`,
    /// which is a network round trip, and that gap is exactly where a second
    /// tap arrives. See `start(part:of:quality:server:)`.
    @ObservationIgnored private var startingParts: Set<String> = []
    /// Parts whose transfer has finished and whose file is being installed,
    /// keyed by `taskDescription`.
    ///
    /// For that moment a part is in no other record: its task has left the
    /// session's list and `inFlight`, and the store still says
    /// `.downloading`. A stall check landing there read it as abandoned and
    /// fetched the whole file again (developer's log, 2026-10-10).
    @ObservationIgnored private var installingParts: Set<String> = []
    /// Starts the listener withdrew while they were mid-way (pre-submission
    /// hardening CC7).
    ///
    /// A part in `startingParts` is invisible to `cancel`, `remove` and
    /// forgetting a server: it has no task yet for them to stop. So `start`
    /// came back from building its request and created a task for a download
    /// that had just been cancelled, deleted, or belonged to a server just
    /// signed out of. Each of those marks the starts in flight here, before
    /// its own first `await`, and `start` looks after every one of its own.
    @ObservationIgnored private var abandonedStarts: Set<String> = []
    /// Moved for an item each time the listener withdraws it: cancelled or
    /// deleted, or everything deleted (CC6).
    ///
    /// The loops that start an item's parts do it one at a time, each start
    /// awaiting its request, so a cancel landing between two of them left the
    /// loop to start the rest of the book. Each loop takes the mark before it
    /// begins and stops at the first part after it has moved.
    @ObservationIgnored private var withdrawals: [MediaID: Int] = [:]
    @ObservationIgnored private var withdrawalsOfEverything = 0

    private func withdrawalMark(for id: MediaID) -> Int {
        withdrawals[id, default: 0] &+ withdrawalsOfEverything
    }

    /// Parts waiting for a transfer slot, oldest first.
    ///
    /// **The cap this implements is global, not per item.** The existing
    /// `startingParts`/`inFlight` guards make one part produce one task, which is
    /// a different question from how many parts may be fetching at once — and
    /// nothing asked that one. `downloadAll` loops every track of a playlist and
    /// calls `download` on each, so a real device log shows `Started part 0 task
    /// 1` through `task 62`: sixty-two FLAC files, 13MB to 142MB, roughly two
    /// gigabytes opened against one self-hosted server at once. That starves
    /// anything else asking the same server — streaming most of all, which is the
    /// thing a listener is most likely to be doing *while* a playlist downloads.
    ///
    /// Stored as ids rather than resolved servers: a server can be replaced
    /// between queueing and starting, and holding the old one would fetch from a
    /// connection the listener has since signed out of.
    @ObservationIgnored private var waiting: [(id: MediaID, partIndex: Int, quality: StreamQuality)] = []

    /// How many parts may transfer at once.
    ///
    /// Three, chosen with the person whose server this is: enough that one slow
    /// file does not hold up a queue, few enough to leave a home connection room
    /// to stream at the same time.
    public nonisolated static let maximumConcurrentDownloads = DownloadConcurrency.whileIdle

    /// Whether the player is pulling audio off a server right now.
    ///
    /// A closure rather than a stored flag, for the same reason
    /// `currentlyPlaying` is one: it is asked at the moment a slot is about to
    /// be taken, so it cannot go stale. Unset in a test, which is the same as
    /// "nothing is streaming".
    @ObservationIgnored public var isStreaming: (@MainActor () -> Bool)?

    /// Whether a new download may start, asked once per thing asked for.
    ///
    /// The answer is `ProStore`'s (`AppServices` connects the two): a free
    /// listener has a small allowance and the podcast sweep has none. It is
    /// asked **here**, in the three public ways a download can begin, rather
    /// than by each screen with a Download button, because there are nine of
    /// those and the tenth would forget. Unset in a test, which admits
    /// everything.
    ///
    /// Never asked about anything already begun: retrying, resuming and
    /// removing are not new downloads, and a listener must always be able to
    /// finish or delete what is on their own device.
    @ObservationIgnored public var admits: (@MainActor (DownloadRequestSource) -> Bool)?

    /// Whether the podcast sweep may download at all. Asked before it
    /// resolves anything, because resolving is not free: see
    /// `PodcastAutoDownloader.sweep`.
    public var admitsAutomaticDownloads: Bool { admits?(.automatic) ?? true }

    /// Told when something a listener asked for has actually been queued, so
    /// a free allowance is spent by a download and not by a tap that found
    /// the server down or everything already here.
    @ObservationIgnored public var onListenerDownloadQueued: (@MainActor () -> Void)?

    /// Whether the app is on screen and active. Asked at the moment a slot is
    /// about to be taken, like `isStreaming`, so a background launch, which
    /// never shows a window, cannot leave a stale answer behind. Unset in a
    /// test, which is the same as "on screen".
    @ObservationIgnored public var isInForeground: (@MainActor () -> Bool)?

    /// How many transfers may be running *now* — see `DownloadConcurrency`.
    var concurrencyLimit: Int {
        DownloadConcurrency.limit(
            isStreaming: isStreaming?() ?? false,
            isInForeground: isInForeground?() ?? true
        )
    }

    /// Fills any free transfer slots.
    ///
    /// Public because the limit moves: it drops to one while something is
    /// streaming and back up when that stops, and nothing else would notice
    /// until a transfer happened to finish. `AppServices` prods this from the
    /// player's own durable-position report, which fires on pause and stop.
    public func fillTransferSlots() async {
        await startNextWaiting()
    }

    /// Gives every part still waiting for a slot to the background session,
    /// for when the app leaves the screen (developer's device, 2026-10-10).
    ///
    /// The queue lives in this process, and with nothing playing iOS suspends
    /// the process moments after the screen locks. The parts already handed
    /// over carried on; the rest waited for iOS to wake the app, which it does
    /// only once every running transfer has finished, and a task started from
    /// such a wake is one iOS treats as discretionary and may hold until the
    /// phone is on a charger. Called as the scene becomes inactive, while the
    /// app still counts as in the foreground, so the tasks are not
    /// discretionary. Nothing happens while something streams: the stream
    /// keeps the app running, and it needs the connection. See
    /// `DownloadConcurrency`.
    ///
    /// Leaving is taken as said rather than asked of `isInForeground`, which
    /// reads the app's state and may not have caught up with the scene's.
    public func handOverQueue() async {
        let before = waiting.count
        await startNextWaiting(
            limit: DownloadConcurrency.limit(isStreaming: isStreaming?() ?? false, isInForeground: false)
        )
        let handed = before - waiting.count
        guard handed > 0 else { return }
        DownloadLog.session.info(
            "Handed \(handed, privacy: .public) queued part(s) to the system as the app left the screen"
        )
    }

    /// Transfers occupying a slot — running, plus those mid-creation.
    ///
    /// `startingParts` counts because a part spends a whole network round trip in
    /// `server.downloadRequest` before it reaches `inFlight`, and ignoring that
    /// window is how a burst of taps all pass a check that reads `inFlight`
    /// alone — the same gap the duplicate guard was written for.
    var activeTransferCount: Int { inFlight.count + startingParts.count }

    /// How many parts are holding a place in the queue. For tests, which would
    /// otherwise have to infer it from timing.
    var waitingCount: Int { waiting.count }

    @ObservationIgnored private let sessionIdentifier: String

    /// Called once every delivered file from a background wake has been
    /// installed. See `finishBackgroundEvents`. `AppServices` sets it to connect the servers and restart
    /// what is owed, since a background launch has no window to do that.
    @ObservationIgnored public var onBackgroundEventsDelivered: (@MainActor () async -> Void)?

    @ObservationIgnored private var backgroundEventsCompletion: (() -> Void)?

    /// Parts asked for again after a 401. See `fail`.
    @ObservationIgnored private var signedAgain: Set<String> = []

    /// Delivered results whose install has not finished yet.
    @ObservationIgnored nonisolated let deliveries = PendingDeliveries()
    /// The periodic check for parts that are queued but not actually fetching.
    @ObservationIgnored private var watchdog: Task<Void, Never>?

    /// The latest byte count per live transfer, written straight from the
    /// session's delegate queue and drained on a timer.
    ///
    /// **`didWriteData` fires once per chunk written** — hundreds of times a
    /// second per transfer on a local network, times three concurrent
    /// transfers. It used to spawn an unstructured `Task` each time, which
    /// hopped to the main actor, hopped again to the `DownloadStore` actor,
    /// hopped back, and wrote `manifests`; and under `@Observable` writing one
    /// element still notifies every observer of the whole array, so each chunk
    /// cost a SwiftUI update pass across every screen showing a download.
    /// Arriving faster than the main actor can drain them, those tasks queue
    /// with nothing bounding the backlog.
    ///
    /// §3.38 took the whole-array rebuild off this path and said plainly that
    /// it did not remove the notification. This removes the notification's
    /// *rate*: the callback now takes a lock and assigns one struct, and the
    /// screen catches up four times a second — faster than anyone can read a
    /// percentage.
    @ObservationIgnored nonisolated let progressInbox = DownloadProgressInbox()
    /// Drains `progressInbox` while anything is transferring, and stops itself
    /// when nothing is.
    @ObservationIgnored private var progressPump: Task<Void, Never>?
    /// How often the screen catches up with what has actually been written.
    @ObservationIgnored private static let progressPublishInterval = Duration.milliseconds(250)
    /// Smaller than any real audio file; anything under this is an error body.
    @ObservationIgnored private static let minimumPlausibleAudioBytes: Int64 = 4_096

    /// Set if the background session is ever invalidated.
    ///
    /// **Nothing should invalidate it, ever.** A background session cannot be
    /// replaced — its identifier is a cache key, so the "new" one is the same
    /// object — which means invalidating it leaves this manager holding a dead
    /// session it goes on creating tasks against for the rest of the process.
    /// That is what turning "Download over mobile data" on used to do.
    ///
    /// Recorded rather than assumed, so the tests can prove it stays false, and
    /// logged because until now an invalidated session was entirely invisible:
    /// downloads simply stopped happening, with nothing to say why.
    @ObservationIgnored private(set) var hasInvalidatedSession = false

    /// What the session was actually built with — permissive, always. The
    /// listener's preference lives on each request instead. See `makeSession`.
    var sessionAllowsCellularAccess: Bool { engine.allowsCellularAccess }

    /// Whether downloads may use mobile data.
    ///
    /// Off by default: an audiobook is hundreds of megabytes, and spending
    /// someone's allowance without asking is not a decision an app gets to make.
    public private(set) var allowsCellular: Bool

    /// What new downloads ask the server for.
    ///
    /// Ignored by a server that cannot re-encode — Audiobookshelf serves the
    /// original file whatever is asked — so it is applied per item, from the
    /// capabilities of the server that owns it.
    public var preferredQuality: DownloadQuality = .original

    /// The ceiling downloads are kept under, if any.
    public var storageLimit: DownloadStorageLimit = .unlimited

    /// What the player is on. Never evicted: deleting the audio out from under
    /// playback is the one eviction nobody would forgive.
    ///
    /// A closure rather than a stored id, so it cannot go stale — the manager
    /// asks at the moment it is about to delete something.
    @ObservationIgnored public var currentlyPlaying: (@MainActor () -> MediaID?)?

    /// What the listener has done with a download, asked as something is
    /// about to be evicted (`DownloadEviction`). Unset in a test, where
    /// everything is untouched.
    @ObservationIgnored public var listeningState: (@MainActor (MediaID) -> DownloadListening)?

    /// How a cover is fetched. Replaced only by tests.
    ///
    /// A seam for the same reason `NowPlayingPresenter.fetchArtworkData` and
    /// `ArtworkCache.fetchData` are ones: what is worth testing here is what
    /// happens when a server answers **200 with something that is not an
    /// image**, which cannot be staged through a real session and which would
    /// otherwise be written to disk as this item's cover for ever.
    ///
    /// Pinned, not `.shared`. Without it a listener running a self-signed
    /// server — a case this app exists to support — downloads no covers at all.
    /// And through `data(from:)`, which is where a manifest's unsigned cover
    /// URL is signed for the one request that fetches it.
    @ObservationIgnored
    public var fetchArtworkData: @Sendable (URL) async throws -> (Data, URLResponse) = {
        try await PinnedURLSession.data(from: $0)
    }

    /// The certificate pins a download's TLS challenge is answered from.
    /// `PinnedHosts.shared` but for a test, which must not race the rest of
    /// the suite over the shared registry.
    @ObservationIgnored private nonisolated let pins: PinnedHosts

    public init(
        store: DownloadStore = DownloadStore(),
        sessionIdentifier: String = "uk.co.quietlyuseful.quietcast.downloads",
        allowsCellular: Bool = false,
        pins: PinnedHosts = .shared,
        makeEngine: (String, PinnedHosts, any TransferEngineDelegate) -> any TransferEngine = PlatformTransfers.engine
    ) {
        self.store = store
        self.sessionIdentifier = sessionIdentifier
        self.allowsCellular = allowsCellular
        self.pins = pins
        super.init()
        engine = makeEngine(sessionIdentifier, pins, self)
        DownloadLog.session.info(
            "Download session ready, cellular \(allowsCellular ? "allowed" : "off", privacy: .public)"
        )
    }

    /// **The engine is permissive about mobile data, on purpose**, and the
    /// listener's actual preference is applied per *request*, in
    /// `start(part:of:quality:server:)`. A background session's configuration
    /// cannot be changed and the session cannot be replaced: its identifier is
    /// a **cache key**, and asking again returns the existing session with the
    /// new configuration discarded (`DownloadCellularPreferenceTests`). So a
    /// session built refusing mobile data could never be talked out of it, and
    /// "Download over mobile data" was a switch that changed a label and
    /// nothing else. See `BackgroundTransferEngine`.

    /// Applies the listener's mobile-data preference to everything queued from
    /// now on, and stops anything that is running if they have just said no.
    ///
    /// **Touches no session.** This used to invalidate the background session
    /// and build a replacement, which is the one thing a background session
    /// cannot do — see `makeSession`. The result was an app holding an
    /// invalidated session from the moment the switch was first touched, with
    /// every later download tap creating a task on it.
    ///
    /// Turning it *on* needs nothing torn down: transfers already running are
    /// on Wi-Fi by definition, and the next request simply carries the new
    /// permission. Turning it *off* does, because a transfer running right now
    /// may be spending mobile data — those are cancelled and left pending, and
    /// their resume data is deliberately **not** kept, for the reason on
    /// `cancelPreservingResumeData(keepingResumeData:)`.
    public func setAllowsCellular(_ allowed: Bool) async {
        guard allowed != allowsCellular else { return }
        allowsCellular = allowed

        guard !allowed else {
            DownloadLog.session.info("Downloads may now use mobile data")
            return
        }

        // Deliberately *not* keeping resume data here — see the parameter's own
        // note. Everything these parts refetch will be refetched over Wi-Fi,
        // which is the whole point of the switch having just been turned off.
        await cancelPreservingResumeData(keepingResumeData: false)

        // Mark anything that was in progress as pending again so it is picked up
        // on the next attempt rather than sitting half-done for ever — and drop
        // its resume data for the reason above.
        //
        // The store is swept as well as the live tasks, not instead of them: a
        // part left `.downloading` by a previous launch has saved resume data
        // and **no task in this session at all**, so the cancel pass above never
        // reaches it. That is the ordinary state after a relaunch, which makes
        // it the likeliest one to carry a cellular-permitted request back in.
        for manifest in await store.all() {
            for part in manifest.parts {
                guard case .downloading = part.state else { continue }
                await store.clearResumeData(forPart: part.index, of: manifest.id)
                await store.updatePart(part.index, of: manifest.id, state: .pending)
            }
        }
        await refresh()
        DownloadLog.session.info("Downloads are back to Wi-Fi only")
    }

    public func attach(servers: [MediaKind: any MediaServer]) {
        serversByKind = servers
        for server in servers.values {
            forgottenServers.remove(server.id)
        }
    }

    /// Called when an item's local files change — completed, or removed.
    ///
    /// The player uses it to move onto downloaded audio without the listener
    /// doing anything, and back to streaming if the download is deleted.
    @ObservationIgnored public var onSourcesChanged: (@MainActor (MediaID) async -> Void)?

    /// Puts back downloads orphaned by a server whose id changed under them.
    ///
    /// See `DownloadStore.adoptOrphanedServerIdentities`. Called before the
    /// first `refresh()` of a launch, and from nothing else: it is a local read
    /// off `UserDefaults` and a folder rename, so it works in a tunnel, and
    /// running it ahead of `reconcile()` is what keeps a re-filed manifest from
    /// being checked against the folder it no longer uses.
    public func adoptOrphanedServerIdentities(
        knownServerIDs: Set<UUID>,
        currentByKind: [MediaKind: UUID]
    ) async {
        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: knownServerIDs,
            currentByKind: currentByKind
        )
        guard adopted > 0 else { return }
        manifests = await store.all()
    }

    /// The key under which the one-shot below records that it has run.
    @ObservationIgnored
    static let repairedPodcastMetadataKey = "quietcast.downloads.repairedPodcastMetadata.v2"

    /// Puts the show's name back on podcast manifests that captured a rendered
    /// relative date instead of one.
    ///
    /// The Audiobookshelf adapter used to hand every episode entry the string
    /// `"2 hr ago"` as its `subtitle`, measured against the clock at the moment
    /// of the browse. `download(_:)` copies an item's subtitle onto the
    /// manifest, and `DownloadGrouping.title(for:newest:)` titles a whole
    /// show's group from its newest manifest's subtitle — so an episode
    /// downloaded two hours after it was published was still captioned "2 hr
    /// ago" days later, and the show's row on the Downloads tab was *named*
    /// that. Fixed at the source; this is the copy already on the device,
    /// which the source cannot reach — `retry` and a re-download refresh a
    /// manifest's title and subtitle, but nobody re-downloads something that
    /// is already downloaded.
    ///
    /// One browse per **show**, not per episode: `.podcast(id:)` returns every
    /// episode of a show in one request, so a device holding forty episodes of
    /// three shows pays three. Best effort, and the flag is only set once
    /// every show answered — a launch in a tunnel must not count as done, or
    /// the repair is spent on nothing.
    public func repairPodcastMetadata(defaults: any KeyValueStore = PlatformDefaults.standard) async {
        guard !defaults.bool(forKey: Self.repairedPodcastMetadataKey) else { return }

        // `subID` present is what makes it an episode: a podcast manifest
        // without one is the show itself, which never carried the bad value.
        let episodes = manifests.filter { $0.id.kind == .podcast && $0.id.subID != nil }
        guard !episodes.isEmpty else {
            defaults.set(true, forKey: Self.repairedPodcastMetadataKey)
            return
        }
        guard let server = serversByKind[.podcast] else { return }

        var repaired = 0
        var everyShowAnswered = true

        for showID in Set(episodes.map(\.id.remoteID)) {
            guard let page = try? await server.browse(
                BrowseRequest(target: .podcast(id: showID), offset: 0, limit: 1_000)
            ) else {
                everyShowAnswered = false
                continue
            }
            let bySubID = Dictionary(
                page.entries.compactMap { entry in entry.id.subID.map { ($0, entry) } },
                uniquingKeysWith: { first, _ in first }
            )
            for manifest in episodes where manifest.id.remoteID == showID {
                guard let subID = manifest.id.subID, let entry = bySubID[subID] else { continue }
                // The publish date too, since 2026-09-27: a manifest from
                // before it was captured has none, and the Downloads row wants
                // it (forensic audit V7). Only filled, never blanked.
                // Applied to the manifest as stored now, not the copy read
                // before the browse: a part may have finished in between
                // (pre-submission hardening CC8).
                let changed = await store.update(manifest.id) { stored in
                    let date = stored.publishedAt ?? entry.publishedAt
                    guard entry.title != stored.title
                        || entry.subtitle != stored.subtitle
                        || date != stored.publishedAt
                    else { return false }
                    stored.title = entry.title
                    stored.subtitle = entry.subtitle
                    stored.publishedAt = date
                    return true
                }
                if changed { repaired += 1 }
            }
        }

        if repaired > 0 {
            DownloadLog.session.info(
                "Repaired captured metadata on \(repaired, privacy: .public) podcast download(s)"
            )
            await refresh()
        }
        if everyShowAnswered {
            defaults.set(true, forKey: Self.repairedPodcastMetadataKey)
        }
    }

    public func refresh() async {
        await store.reconcile()
        manifests = await store.all()
        bytesOnDisk = await store.totalBytesOnDisk()
        orphanedBytes = await store.orphanedBytes()
    }

    /// Deletes downloaded audio that can no longer be identified.
    ///
    /// Left to the user rather than done on sight: it is their audio and their
    /// storage. Everything it removes is on a server they own.
    public func reclaimOrphanedFiles() async {
        await store.reclaimOrphanedFolders()
        await refresh()
    }

    public func manifest(for id: MediaID) -> DownloadManifest? {
        manifests.first { $0.id == id }
    }

    public func isDownloaded(_ id: MediaID) -> Bool {
        manifest(for: id)?.state.isPlayableOffline ?? false
    }

    /// Whether there is enough on disk to start this item without a server.
    ///
    /// Distinct from `isDownloaded`, deliberately. `isDownloaded` is "the whole
    /// thing is here" — the right question for a "Downloaded" badge, and for
    /// deciding whether a download can be removed safely. This is "there is
    /// *some* of this on disk, so playback must not go to the network to find
    /// it" — the right question for the resume path, which otherwise awaits
    /// `bootstrap()`/`connectAll()` for a book that could have started from the
    /// file already on the phone. One missing part of a long audiobook must not
    /// turn a resume into a two-minute wait on a server that is not there
    /// (§3.58, reopened). Any completed part is enough: `offlineItem` plays
    /// what it has and skips what it does not.
    public func canPlayOffline(_ id: MediaID) -> Bool {
        manifest(for: id)?.parts.contains { $0.state.isCompleted } ?? false
    }

    // MARK: - Starting

    /// Queues every part of an item.
    ///
    /// Takes a resolved `PlaybackItem` rather than an entry, because the part
    /// list only exists once the server has produced a timeline.
    /// - Parameter quality: overrides the preference, for a caller that has a
    ///   reason to. Left `nil`, the preference applies where the server can
    ///   honour it.
    /// - Parameters:
    ///   - groupID: the playlist or album's own remote id, when this track is
    ///     being downloaded as part of one — see `DownloadManifest.groupID`.
    ///     Ignored for anything that isn't music.
    ///   - groupTitle: that playlist or album's own name, captured alongside.
    ///   - groupIndex: this track's position within that playlist or album —
    ///     see `DownloadManifest.groupIndex`.
    ///   - groupIsPlaylist: whether `groupID` names a playlist rather than an
    ///     album — see `DownloadManifest.groupIsPlaylist`.
    /// One item in a batch, with its place in the collection it came from.
    ///
    /// A batch cannot derive `groupIndex` from array position: callers skip
    /// what is already downloaded, so the positions in the array are not the
    /// positions on the record — and `groupIndex` is what keeps an offline
    /// track list in the order the album actually plays.
    public struct PendingDownload: Sendable {
        public let item: PlaybackItem
        public let groupIndex: Int?

        public init(item: PlaybackItem, groupIndex: Int? = nil) {
            self.item = item
            self.groupIndex = groupIndex
        }
    }

    /// - Parameter source: who is asking. A tap is the default; the podcast
    ///   sweep passes `.automatic`, and `PodcastSweepAdmissionTests` fails if
    ///   it ever stops doing so.
    @discardableResult
    public func download(
        _ item: PlaybackItem,
        quality: StreamQuality? = nil,
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIndex: Int? = nil,
        groupIsPlaylist: Bool = false,
        from source: DownloadRequestSource = .listener
    ) async -> DownloadRequestOutcome {
        await download(
            [PendingDownload(item: item, groupIndex: groupIndex)],
            quality: quality,
            groupID: groupID,
            groupTitle: groupTitle,
            groupIsPlaylist: groupIsPlaylist,
            from: source
        )
    }

    /// Queues several items as one operation.
    ///
    /// **`remove(_:)` was given this treatment and `download` was not**, which
    /// is the same half-applied fix `MediaServer.fullBrowse` was: removing a
    /// 40-track album one id at a time published `manifests` forty times and
    /// rewrote the whole store forty times underneath, so it was batched —
    /// and every screen that downloads a collection went on calling the
    /// single-item version once per track.
    ///
    /// Each of those calls did `store.save` (a write of *every* manifest),
    /// `prepareDirectory`, and then a full `refresh()` — a `reconcile()` over
    /// the whole store, plus `orphanedBytes()`, which enumerates the entire
    /// downloads directory with `fileSizeKey` on every file. On the 62-track
    /// playlist a real device log records, that is 62 whole-store writes, 62
    /// reconciles and 62 directory walks, on the actor everything else needing
    /// a download queues behind — the precise mechanism §3.40 identified for
    /// "deleting a different, already downloaded episode mid-download simply
    /// did nothing".
    ///
    /// One save, one refresh, one artwork pass.
    @discardableResult
    public func download(
        _ pending: [PendingDownload],
        quality: StreamQuality? = nil,
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIsPlaylist: Bool = false,
        from source: DownloadRequestSource = .listener
    ) async -> DownloadRequestOutcome {
        guard admits?(source) ?? true else { return .needsPro }
        let queued = await queue(
            pending,
            quality: quality,
            groupID: groupID,
            groupTitle: groupTitle,
            groupIsPlaylist: groupIsPlaylist
        )
        guard queued > 0 else { return .nothingNeeded }
        if source == .listener { onListenerDownloadQueued?() }
        return .queued(queued)
    }

    /// Queues a batch with nobody asked: the part of `download` that every
    /// public way in shares once it has been admitted.
    ///
    /// - Returns: how many items were handed to the queue with something
    ///   still to fetch.
    private func queue(
        _ pending: [PendingDownload],
        quality: StreamQuality? = nil,
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIsPlaylist: Bool = false
    ) async -> Int {
        guard !pending.isEmpty else { return 0 }

        var manifests: [DownloadManifest] = []
        var queued: [(id: MediaID, quality: StreamQuality, server: any MediaServer)] = []
        // Resolved once per kind rather than once per item: it is an `await` on
        // the server's capabilities and the answer cannot differ within a batch.
        var qualityByKind: [MediaKind: StreamQuality] = [:]
        var convertsByKind: [MediaKind: Bool] = [:]

        for entry in pending {
            let item = entry.item
            guard let server = serversByKind[item.id.kind] else { continue }
            guard !item.timeline.isEmpty else { continue }

            let resolved: StreamQuality
            if let quality {
                resolved = quality
            } else if let known = qualityByKind[item.id.kind] {
                resolved = known
            } else {
                resolved = await resolvedQuality(for: server)
                qualityByKind[item.id.kind] = resolved
            }
            if convertsByKind[item.id.kind] == nil {
                convertsByKind[item.id.kind] = await server.capabilities.supportsTranscoding
            }
            // "Original" of a file this device cannot play would be a download
            // that never plays: fetched as the MP3 a stream of it is (C1).
            let effective = Self.downloadQuality(
                resolved,
                source: item.quality,
                serverConverts: convertsByKind[item.id.kind] ?? false
            )

            let manifest = await preparedManifest(
                for: item,
                quality: effective,
                groupID: groupID,
                groupTitle: groupTitle,
                groupIndex: entry.groupIndex,
                groupIsPlaylist: groupIsPlaylist,
                server: server
            )
            manifests.append(manifest)
            queued.append((manifest.id, effective, server))
        }

        guard !manifests.isEmpty else { return 0 }

        // One write for the whole batch. `persist()` encodes every manifest
        // there is, so this is the line that was costing N of them. Merged
        // with what is stored now, since each was read before the awaits
        // above (pre-submission hardening CC8).
        await store.saveQueued(manifests)
        for manifest in manifests {
            try? await store.prepareDirectory(for: manifest.id)
        }

        for (index, entry) in queued.enumerated() {
            let mark = withdrawalMark(for: entry.id)
            for part in manifests[index].parts where !part.state.isCompleted {
                guard withdrawalMark(for: entry.id) == mark else { break }
                await start(part: part.index, of: entry.id, quality: entry.quality, server: entry.server)
            }
        }

        await refresh()
        ServerLog.library.info(
            """
            Queued \(manifests.count, privacy: .public) download(s), \
            \(manifests.reduce(0) { $0 + $1.parts.count }, privacy: .public) part(s)
            """
        )

        // **Behind the audio, never in front of it.** A cover is one small
        // request and the audio is gigabytes, so this must not be awaited on
        // the path a tap goes down — but it does have to happen *now*, while
        // there is a server to ask, because the whole point is to have it when
        // there is not.
        let ids = manifests.map(\.id)
        Task { [weak self] in await self?.captureArtwork(for: ids) }
        return manifests.filter { manifest in
            manifest.parts.contains { !$0.state.isCompleted }
        }.count
    }

    /// How many items are resolved before the first of them starts fetching.
    ///
    /// Resolving is a per-item question only the server can answer — for
    /// Audiobookshelf a play session, for Subsonic nothing at all — so a whole
    /// album cannot be resolved in one request. Chunking keeps the bookkeeping
    /// batched without making the first byte wait on the last resolve: a
    /// 62-track playlist becomes six store writes instead of 62, and starts
    /// transferring after twelve rather than after all of them.
    public static let queueChunk = 12

    /// Downloads a whole collection, resolving each item through the caller's
    /// own store.
    ///
    /// **One implementation, because there were three hand-copied ones.**
    /// `LibraryView`, `HomeView` and `SearchView` each carried their own
    /// `toggleDownload` body, and §6 already records two of them having drifted
    /// — narrowed to `role != .album`, so a playlist silently downloaded
    /// nothing the moment the menu started offering it one. The resolve differs
    /// per screen and nothing else does, so the resolve is the parameter.
    ///
    /// - Parameter entries: the collection **in its own order**, unfiltered.
    ///   Already-downloaded items are skipped here rather than by the caller,
    ///   so an entry's position survives as `groupIndex` — which is what keeps
    ///   an offline track list in the order the album actually plays.
    @discardableResult
    public func download(
        entries: [MediaEntry],
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIsPlaylist: Bool = false,
        resolve: (MediaEntry) async -> PlaybackItem?
    ) async -> CollectionQueueResult {
        guard admits?(.listener) ?? true else { return CollectionQueueResult(refused: true) }
        let result = await queue(
            entries: entries,
            groupID: groupID,
            groupTitle: groupTitle,
            groupIsPlaylist: groupIsPlaylist,
            resolve: resolve
        )
        // One album is one download, however many tracks it turned out to be.
        if result.queued > 0 { onListenerDownloadQueued?() }
        return result
    }

    /// A whole collection with nobody asked: see `queue(_:quality:…)`.
    private func queue(
        entries: [MediaEntry],
        groupID: String?,
        groupTitle: String?,
        groupIsPlaylist: Bool,
        resolve: (MediaEntry) async -> PlaybackItem?
    ) async -> CollectionQueueResult {
        var chunk: [PendingDownload] = []
        var result = CollectionQueueResult()

        func flush() async {
            guard !chunk.isEmpty else { return }
            _ = await queue(
                chunk,
                groupID: groupID,
                groupTitle: groupTitle,
                groupIsPlaylist: groupIsPlaylist
            )
            chunk = []
        }

        // A playlist may hold a song twice; it is downloaded once, filed at
        // its first place in the list.
        var seen: Set<MediaID> = []
        for (index, entry) in entries.enumerated() {
            guard entry.isPlayable, !isDownloaded(entry.id), seen.insert(entry.id).inserted else { continue }
            guard let item = await resolve(entry) else {
                result.unresolved += 1
                continue
            }
            result.queued += 1
            chunk.append(
                PendingDownload(item: item, groupIndex: groupID == nil ? nil : index)
            )
            if chunk.count >= Self.queueChunk { await flush() }
        }
        await flush()
        return result
    }

    /// Downloads an entry, or removes it if it is already here, and says which
    /// happened.
    ///
    /// **Five hand-copied bodies, one of them the only one that said anything.**
    /// Library, Home and Search each carried a `toggleDownload`, and a book's
    /// page and a track row had two more. Home showed a toast and the rest
    /// showed nothing; all five returned in silence when the server did not
    /// answer, so a tap on Download with the server down did nothing at all.
    /// The fold (a container downloads its children, a playable item itself)
    /// and the outcome are decided here once; each screen only says it.
    ///
    /// - Parameters:
    ///   - children: what is inside a container. Not called for a playable entry.
    ///   - resolve: turns one playable entry into something with parts to fetch.
    public func toggle(
        _ entry: MediaEntry,
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIndex: Int? = nil,
        groupIsPlaylist: Bool = false,
        children: () async throws -> [MediaEntry],
        resolve: (MediaEntry) async throws -> PlaybackItem
    ) async -> DownloadRequestOutcome {
        if isDownloaded(entry.id) {
            // Before the question below, and never subject to it: removing is
            // not a new download.
            await remove(entry.id)
            return .removed
        }
        // Asked before the server is, so a listener who is going to be shown
        // the paywall is not made to wait on a round trip first. **Never of
        // something already begun** (§3.91): a download that stopped part way
        // reads "Download" on its row, and finishing it is not a new one.
        let alreadyBegun = manifest(for: entry.id) != nil
        guard alreadyBegun || (admits?(.listener) ?? true) else { return .needsPro }
        guard entry.isPlayable else {
            let members: [MediaEntry]
            do {
                members = try await children()
            } catch {
                DownloadLog.session.error(
                    "Could not list what to download: \(LogSafe.describe(error), privacy: .public)"
                )
                return .unreachable
            }
            let result = await queue(
                entries: members,
                groupID: groupID,
                groupTitle: groupTitle,
                groupIsPlaylist: groupIsPlaylist
            ) { try? await resolve($0) }
            if result.queued > 0 { onListenerDownloadQueued?() }
            return result.outcome
        }
        do {
            let item = try await resolve(entry)
            let queued = await queue(
                [PendingDownload(item: item, groupIndex: groupIndex)],
                groupID: groupID,
                groupTitle: groupTitle,
                groupIsPlaylist: groupIsPlaylist
            )
            if queued > 0, !alreadyBegun { onListenerDownloadQueued?() }
            return queued > 0 ? .queued(1) : .nothingNeeded
        } catch {
            DownloadLog.session.error(
                "Could not resolve a download: \(LogSafe.describe(error), privacy: .public)"
            )
            return .unreachable
        }
    }

    /// Builds the manifest one item will be fetched against, without touching
    /// the store. Split out so a batch can collect them and write once.
    private func preparedManifest(
        for item: PlaybackItem,
        quality: StreamQuality,
        groupID: String?,
        groupTitle: String?,
        groupIndex: Int?,
        groupIsPlaylist: Bool,
        server: any MediaServer
    ) async -> DownloadManifest {
        var manifest: DownloadManifest
        if let fresh = await startedAfresh(for: item, quality: quality) {
            manifest = fresh
        } else if let stored = await store.manifest(for: item.id) {
            manifest = stored
        } else {
            manifest = DownloadManifest.make(
                for: item, quality: quality, groupID: groupID, groupTitle: groupTitle,
                groupIndex: groupIndex, groupIsPlaylist: groupIsPlaylist
            )
        }
        // Always refreshed, not only backfilled: a manifest already on disk
        // may have captured the wrong title — an episode mistitled under its
        // show's own name is the case this was found from — and `item` here
        // was just freshly resolved, which is the one place that mistake can
        // still be corrected. A retry or a re-download is the only path back
        // to a manifest that was never going to fix itself otherwise.
        manifest.title = item.title
        manifest.subtitle = item.subtitle
        manifest.album = item.album ?? manifest.album
        manifest.publishedAt = item.publishedAt ?? manifest.publishedAt
        manifest.replayGain = item.replayGain ?? manifest.replayGain
        // Refreshed for the same reason the title is: a manifest written before
        // quality was captured at all holds `nil`, and this is the one moment a
        // freshly-resolved item can fill it in. Only ever set from something —
        // an item that says nothing must not blank out what is already there.
        if let quality = item.quality { manifest.sourceQuality = quality }
        // Only set, never cleared: a caller that already knows the group
        // (queuing a whole playlist) always passes it, but a caller that
        // does not (retrying one already-queued part) must not blank out
        // what an earlier call already captured.
        if let groupID {
            manifest.groupID = groupID
            manifest.groupTitle = groupTitle
            manifest.groupIndex = groupIndex
            manifest.groupIsPlaylist = groupIsPlaylist
        }
        // Kept on the manifest so the Downloads list can draw covers without
        // going back to a server that may not be reachable — which is rather the
        // point of a downloads screen.
        //
        // **`.remote` is captured too, not only `.url`.** Matching on `.url`
        // alone made this depend on the caller having resolved the cover
        // already, and a caller that had not left `artworkURL` nil — which is
        // how a playlist downloaded before browse learned to fall back to the
        // album's cover token ended up with manifests that know no cover at
        // all. That is not a cosmetic gap: it is what makes
        // `PlaybackController.filling(_:from:)` substitute the queue entry's
        // own `.remote` reference, and the lock screen could not resolve one.
        // The server is already in hand here, so there is no reason to ask a
        // caller to have done it.
        //
        // **Kept unsigned.** It is signed when it is fetched; anything handed
        // in signed, by a caller or a server stand-in, is redacted here too.
        if manifest.artworkURL == nil {
            switch item.artwork {
            case let .url(url), let .local(url):
                manifest.artworkURL = CredentialRedaction.redacting(url)
            case let .remote(coverID):
                manifest.artworkURL = (try? await server.artworkURL(for: coverID, size: 600))
                    .map(CredentialRedaction.redacting)
            case .none:
                break
            }
        }

        // Re-queue anything not already on disk, so this doubles as retry.
        for index in manifest.parts.indices where !manifest.parts[index].state.isCompleted {
            manifest.parts[index].state = .pending
            // Asking directly earns a fresh budget: whatever exhausted the last
            // one may well have been the server being off at the time.
            manifest.parts[index].attemptCount = 0
        }
        return manifest
    }

    /// Starts a download again when the item's files on the server are no
    /// longer the ones it was made from, and returns the new record; `nil`
    /// when there is no download or it still matches.
    ///
    /// What was fetched is deleted: it cannot be told which of the old files
    /// are still in the book, or where. The listener's Keep, the date it was
    /// pinned, its group and its cover stay.
    private func startedAfresh(for item: PlaybackItem, quality: StreamQuality) async -> DownloadManifest? {
        guard let stored = await store.manifest(for: item.id), !stored.matches(item.timeline) else { return nil }
        DownloadLog.session.info(
            """
            A download's files changed on the server \
            (\(stored.parts.count, privacy: .public) part(s) before, \
            \(item.timeline.parts.count, privacy: .public) now); starting it again
            """
        )
        dequeueAll(of: item.id)
        abandonStarts { $0.id == item.id }
        for task in await engine.transfers() where Self.parseTaskDescription(task.label)?.id == item.id {
            inFlight.removeValue(forKey: task.transferID)
            removedTaskIDs.insert(task.transferID)
            task.cancel()
        }
        var fresh = DownloadManifest.make(
            for: item, quality: quality, now: stored.pinnedAt, groupID: stored.groupID,
            groupTitle: stored.groupTitle, groupIndex: stored.groupIndex, groupIsPlaylist: stored.groupIsPlaylist
        )
        fresh.isKept = stored.isKept
        fresh.artworkURL = stored.artworkURL
        fresh.artworkFileName = stored.artworkFileName
        await store.replaceChanged(fresh)
        await onSourcesChanged?(item.id)
        return await store.manifest(for: item.id)
    }

    /// Fetches this download's cover and writes it beside its audio.
    ///
    /// **A downloaded item has to carry everything needed to show it, not just
    /// to play it.** `artworkURL` on the manifest is the *remote* cover,
    /// captured at download time — and every offline surface drew from it, so
    /// a phone full of downloads showed grey letter tiles for all of them the
    /// moment it lost signal. Worse than blank: `waitsForConnectivity` means
    /// each of those requests waits rather than failing, so a Downloads tab
    /// offline held one open per row for two minutes.
    ///
    /// The in-app image cache does not cover this and cannot be made to. It
    /// lives in `Caches`, which iOS purges under storage pressure — precisely
    /// the pressure an app whose job is filling the disk with audio creates —
    /// and it is keyed by the full URL, so an Audiobookshelf cover, whose URL
    /// carries a per-session token, is orphaned wholesale by a sign-in.
    ///
    /// Silent on every failure. A missing cover is a cosmetic loss, and the
    /// repair pass will come back to it.
    private func captureArtwork(for ids: [MediaID]) async {
        // **Grouped by URL, not one fetch per item.** Every track of a record
        // is its own manifest carrying the same `artworkURL`, so downloading a
        // 12-track album used to ask the server for one cover twelve times —
        // the same waste `repairMissingArtwork` was already fixed for, on the
        // path that creates the manifests in the first place.
        var byURL: [URL: [MediaID]] = [:]
        for id in ids {
            guard let manifest = await store.manifest(for: id),
                  manifest.artworkFileName == nil,
                  let url = manifest.artworkURL
            else { continue }
            byURL[url, default: []].append(id)
        }
        guard !byURL.isEmpty else { return }

        var installed = 0
        for (url, group) in byURL {
            guard let data = await fetchCover(from: url) else { continue }
            installed += await installCover(data, for: group)
        }
        // One publish for the batch, rather than one per cover.
        if installed > 0 { await refresh() }
    }

    /// Fetches one cover and says whether it is actually a picture.
    ///
    /// Separated from installing it so the **backfill can share one fetch
    /// across every track of an album**. Every track of a record is its own
    /// manifest carrying the same `artworkURL`, so the first version of the
    /// repair asked the server for one album's cover once per track — a real
    /// device log showed the same byte count six times over.
    private func fetchCover(from url: URL) async -> Data? {
        guard let (data, response) = try? await fetchArtworkData(url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        // **A 200 is not an image.** Navidrome answers a `getCoverArt.view` it
        // cannot satisfy with HTTP 200 and a Subsonic error envelope — 185
        // bytes of JSON — which would otherwise be written to disk as this
        // item's cover and drawn as nothing, for ever, with the remote URL
        // that might one day work now shadowed by it.
        guard ArtworkData.looksLikeAnImage(data), data.count <= Self.maximumArtworkBytes else { return nil }
        return data
    }

    /// Writes one cover into each of several downloads' folders.
    ///
    /// **A copy per item rather than one shared file**, deliberately: a
    /// download's folder is deleted whole when the listener removes it, and a
    /// shared cover would need reference counting to survive that. At roughly
    /// 100 KB against gigabytes of audio the duplication is not worth the
    /// bookkeeping.
    @discardableResult
    private func installCover(_ data: Data, for ids: [MediaID]) async -> Int {
        var installed = 0
        for id in ids {
            guard let fileName = try? await store.saveArtwork(data, for: id) else { continue }
            // Changed where it is stored rather than read and written back: a
            // download may be running across this (CC8).
            let changed = await store.update(id) { stored in
                guard stored.artworkFileName == nil else { return false }
                stored.artworkFileName = fileName
                return true
            }
            if changed { installed += 1 }
        }
        return installed
    }

    /// A cover big enough to be a mistake. Servers are asked for 600px, which
    /// is well under this; anything larger is something other than a thumbnail.
    @ObservationIgnored
    static let maximumArtworkBytes = 8 * 1024 * 1024

    /// Asks the server what cover a download should have, for a manifest that
    /// never captured one.
    ///
    /// Records only the URL. The bytes are `captureArtwork`'s job, so a
    /// manifest repaired here on a launch where the fetch then fails still has
    /// something for the next launch to try.
    private func recoverArtworkURL(for id: MediaID) async {
        guard let server = serversByKind[id.kind] else { return }
        guard let entry = try? await server.entry(for: id) else { return }

        let url: URL?
        switch entry.artwork {
        case let .url(value), let .local(value):
            url = value
        case let .remote(coverID):
            url = try? await server.artworkURL(for: coverID, size: 600)
        case .none:
            url = nil
        }
        guard let url else { return }
        let redacted = CredentialRedaction.redacting(url)
        await store.update(id) { stored in
            guard stored.artworkURL == nil else { return false }
            stored.artworkURL = redacted
            return true
        }
    }

    /// Fetches covers for downloads pinned before covers were downloaded, and
    /// for any whose file has since gone.
    ///
    /// The source fix cannot reach what is already on disk — the same shape as
    /// `repairPodcastMetadata`, and for the same reason: nobody re-downloads
    /// something they already have.
    ///
    /// **Once per launch, not once ever.** `repairPodcastMetadata` is a
    /// `UserDefaults` one-shot because the value it fixes cannot come back;
    /// this one can — a cover unreachable in a tunnel today is worth asking
    /// for tomorrow. But it must not run *twice in one launch*, which it did:
    /// it is called from `performAttach`, and `serversDidChange` deliberately
    /// runs a fresh attach every time the connected set changes, which happens
    /// more than once on an ordinary launch. A real device log shows
    /// `Backfilled cover art for 24 download(s)` twice in a row for that
    /// reason.
    public func repairMissingArtwork() async {
        guard !hasRepairedArtwork else { return }

        let missing = manifests.filter { $0.artworkFileName == nil }
        guard !missing.isEmpty else {
            hasRepairedArtwork = true
            DownloadLog.session.info("Every download already has its cover on disk")
            return
        }

        // **A manifest can be missing the *URL* too, not only the bytes.**
        // Anything pinned before `download(_:)` learned to capture a `.remote`
        // cover token knows no cover at all, and only the server it came from
        // can say. That costs one `entry(for:)` each and cannot be shared, so
        // it gets its own, smaller budget.
        //
        // **And that server may not be attached yet.** `performAttach` runs
        // once per change to the connected set, and a real launch reads
        // `Servers attached: music (was )` followed a moment later by
        // `Servers attached: audiobook,music,podcast (was music)` — so the
        // first run of this has only one of the three. Anything skipped for
        // that reason must not spend the latch, or the run that *could* have
        // done the work is the one that gets turned away.
        var deferredForMissingServer = 0
        var withURL = missing.filter { $0.artworkURL != nil }
        let withoutURL = missing.filter { $0.artworkURL == nil }.shuffled()
        for manifest in withoutURL.prefix(Self.artworkLookupBudget) {
            guard serversByKind[manifest.id.kind] != nil else {
                deferredForMissingServer += 1
                continue
            }
            await recoverArtworkURL(for: manifest.id)
            if let updated = await store.manifest(for: manifest.id), updated.artworkURL != nil {
                withURL.append(updated)
            }
        }

        // **One fetch per distinct cover, not per download.** Every track of an
        // album is its own manifest carrying the same `artworkURL`, so the
        // first version of this asked the server for one record's cover once
        // per track — a device log showed the same byte count six times over,
        // and a phone holding 108 downloads could not finish inside a budget
        // of 24 manifests a launch however many launches it was given. Grouped
        // this way a library of fifteen albums is fifteen requests, and it
        // completes on the first launch.
        var byURL: [URL: [MediaID]] = [:]
        for manifest in withURL {
            guard let url = manifest.artworkURL else { continue }
            byURL[url, default: []].append(manifest.id)
        }

        // Sequential, deliberately. This runs at launch alongside a library
        // load and possibly a resumed download; a burst of requests at exactly
        // that moment costs more than a cosmetic repair is worth. Shuffled so
        // a device whose covers genuinely do not exist cannot spend every
        // launch's budget on the same ones and never reach the rest.
        var covers = 0
        var installed = 0
        var failed = 0
        for (url, ids) in byURL.shuffled().prefix(Self.artworkFetchBudget) {
            guard let data = await fetchCover(from: url) else {
                failed += 1
                continue
            }
            let written = await installCover(data, for: ids)
            guard written > 0 else { continue }
            covers += 1
            installed += written
        }

        if installed > 0 { await refresh() }

        // **Every path out of this says which one it was.** Four of them used
        // to return in silence — nothing owed, no URL to ask with, every fetch
        // refused, or the latch already spent — and a device log showing no
        // line at all could not be told apart from the repair never having run.
        // Same lesson as §3.32's `Progress pull: 0 fetched, 0 known`, which
        // read exactly like a server answering with nothing.
        hasRepairedArtwork = deferredForMissingServer == 0
        DownloadLog.session.info(
            """
            Cover backfill: \(missing.count, privacy: .public) owed, \
            \(installed, privacy: .public) written from \(covers, privacy: .public) fetch(es), \
            \(failed, privacy: .public) refused, \
            \(byURL.count, privacy: .public) cover(s) known, \
            \(deferredForMissingServer, privacy: .public) waiting on a server\
            \(self.hasRepairedArtwork ? "" : "; will retry this launch", privacy: .public)
            """
        )
    }

    /// How many distinct covers one launch will fetch. High enough that an
    /// ordinary library finishes on the first launch, low enough that a very
    /// large one does not put a hundred requests on a home server at once.
    @ObservationIgnored
    static let artworkFetchBudget = 40

    /// How many manifests one launch will ask the server to *identify* a cover
    /// for. Smaller, because these cannot be shared: one request each, and each
    /// may come back with nothing.
    @ObservationIgnored
    static let artworkLookupBudget = 24

    /// Whether the backfill has already run this launch. See
    /// `repairMissingArtwork` — `performAttach` can run more than once.
    @ObservationIgnored private var hasRepairedArtwork = false

    /// Records chapters a download did not capture.
    ///
    /// Manifests pinned before `chapters` existed have none, and chapters come
    /// only from the server — so a downloaded audiobook offline had no chapter
    /// list and no way to get one. `PlaybackController` fetches them in the
    /// background the first time such an item is played and reports them here,
    /// so the second time there is nothing to fetch.
    public func recordChapters(_ chapters: [Chapter], for id: MediaID) async {
        guard !chapters.isEmpty else { return }
        let changed = await store.update(id) { stored in
            // The audio actually on disk for this item, which is what the marks
            // have to cover. Replace when there are none, or when the stored
            // ones do not span the audio and the fetched ones do — a download
            // that captured a wrong-edition chapter list healing itself once
            // the server has the right one (§3.90). Never replace a list that
            // already fits.
            let duration = stored.parts.reduce(0) { $0 + $1.duration }
            let haveUsable = !stored.chapters.isEmpty && stored.chapters.span(duration)
            guard !haveUsable, chapters.span(duration) || stored.chapters.isEmpty else { return false }
            stored.chapters = chapters
            return true
        }
        guard changed else { return }
        await refresh()
        DownloadLog.session.info(
            "Recorded \(chapters.count, privacy: .public) chapter(s) for a download (none, or not matching the audio)"
        )
    }

    /// Issues the request for one part and hands it to the session.
    ///
    /// Shared with the retry pass, which works from the manifest alone — a part
    /// needs only its item, its index and the quality, none of which requires
    /// resolving the item with the server again.
    ///
    /// **One task per part, and the guard lives here.** `retry` and
    /// `retryStalledDownloads` each carried their own "is something already
    /// fetching this?" check and `download` carried none, so tapping Download
    /// twice — or the auto-downloader queueing an episode the watchdog was
    /// already restarting — produced two, four, six tasks writing the same
    /// file. A real log showed `Started part 0 task 3/4/5/6` for one episode
    /// and two separate `Installed part 0 as part-0.mp3, 69530884 bytes` lines
    /// for another.
    ///
    /// The damage was not only wasted bandwidth. Every start records an
    /// attempt, so N duplicates burn the whole `maximumStartAttempts` budget at
    /// once; the next retry pass then reads the part as having failed to start
    /// three times and stamps it `failed`. That is an error the listener cannot
    /// clear, because asking again spawns the same duplicates and burns the
    /// fresh budget just as fast.
    ///
    /// A single choke point rather than a check per caller, so a caller added
    /// later cannot forget it.
    private func start(
        part index: Int,
        of id: MediaID,
        quality: StreamQuality,
        server: any MediaServer
    ) async {
        // Reserved *before* the first `await`. Four taps land as four separate
        // tasks on this actor, and every one of them would otherwise get past a
        // check made against `inFlight` alone — nothing is in `inFlight` until
        // the request comes back, which is the far side of a network round trip.
        let reservation = Self.taskDescription(for: id, part: index)
        guard !startingParts.contains(reservation) else {
            DownloadLog.session.info(
                "Part \(index, privacy: .public) is already being started; ignoring the duplicate ask"
            )
            return
        }
        guard !inFlight.values.contains(where: { $0.id == id && $0.partIndex == index }),
              !installingParts.contains(reservation)
        else {
            DownloadLog.session.info(
                "Part \(index, privacy: .public) is already downloading; ignoring the duplicate ask"
            )
            return
        }
        // **The slot is taken here, after the duplicate guards and before any
        // `await`.** Later would mean several parts passing the check during the
        // round trip that builds their requests, which is exactly the window the
        // guards above exist for.
        guard activeTransferCount < concurrencyLimit else {
            enqueue(part: index, of: id, quality: quality)
            return
        }

        startingParts.insert(reservation)
        defer {
            startingParts.remove(reservation)
            abandonedStarts.remove(reservation)
        }
        // Asked after every `await` below: withdrawn, or its server forgotten.
        var isWithdrawn: Bool {
            abandonedStarts.contains(reservation) || forgottenServers.contains(id.serverID)
        }

        // **Already here is the last duplicate.** A caller working from a
        // manifest it read before an `await` can hold a part as unfinished
        // after it finished; the store is asked now, and every caller is
        // covered at once (developer's log, 2026-10-10: part 36 of a book
        // fetched twice).
        let part = await store.manifest(for: id)?.parts.first { $0.index == index }
        guard !isWithdrawn else { return }
        if part?.state.isCompleted == true {
            DownloadLog.session.info("Part \(index, privacy: .public) is already downloaded; not starting it again")
            return
        }

        // Recorded only once a slot is held. A part that merely queued has not
        // attempted anything, and spending its budget for waiting would stamp it
        // `failed("Couldn't start after 3 attempts.")` for the crime of being
        // fourth in the queue.
        await store.recordAttempt(forPart: index, of: id)
        guard !isWithdrawn else { return }

        // Picking up where a broken transfer stopped. Worth real effort for an
        // audiobook part: without it, a connection dropping at 90% of a 400MB
        // file means fetching all 400MB again.
        if let resumeData = await store.resumeData(forPart: index, of: id) {
            guard !isWithdrawn else { return }
            let task = engine.prepare(resumingFrom: resumeData, label: Self.taskDescription(for: id, part: index))
            track(task, as: (id, index))
            // Consumed: the bytes it describes are the ones this task will now
            // continue from, and reusing it later would resume from a stale
            // offset into a file that has moved on.
            await store.clearResumeData(forPart: index, of: id)
            task.begin()
            DownloadLog.session.info(
                "Resumed part \(index, privacy: .public) task \(task.transferID, privacy: .public) from saved data"
            )
            return
        }

        do {
            var request = try await server.downloadRequest(for: id, part: index, quality: quality)
            guard !isWithdrawn else {
                DownloadLog.session.info("Part \(index, privacy: .public) was withdrawn while it started; not starting it")
                return
            }
            // **Where the mobile-data preference is actually enforced.** The
            // session is permissive because it cannot be anything else; the
            // request is what carries the listener's answer, and it is read at
            // the moment the task is created rather than baked into a session
            // built at launch. See `BackgroundTransferEngine`.
            request.allowsCellularAccess = allowsCellular
            // And the listener's headers for the address (1.4, F12): a
            // background session's task is the request it was made with, so
            // they travel with it through a suspension and a resume.
            request = RequestHeaders.shared.applied(to: request)
            let task = engine.prepare(request, label: Self.taskDescription(for: id, part: index))
            track(task, as: (id, index))
            task.begin()
            DownloadLog.session.info(
                "Started part \(index, privacy: .public) task \(task.transferID, privacy: .public) for \(request.url?.path() ?? "?", privacy: .public)"
            )
        } catch {
            // A withdrawn part keeps the state its withdrawal gave it.
            guard !isWithdrawn else { return }
            await store.updatePart(
                index,
                of: id,
                state: .failed(reason: DownloadErrorText.brief(error)),
                retriesLater: DownloadErrorText.isWorthRetrying(error)
            )
            // The slot this was holding is going spare, and something is waiting
            // for it. Without this a queue of sixty stops dead on one part whose
            // request could not even be built.
            await startNextWaiting()
        }
    }

    /// Records which part a live task is fetching, and makes sure progress from
    /// it reaches the screen.
    ///
    /// The one place `inFlight` gains an entry. Three paths make a transfer
    /// live — a task resumed from saved data, a fresh one, and one adopted from
    /// a previous launch — and each of them also has to start the pump, so a
    /// fourth added later cannot produce a transfer whose progress nothing
    /// publishes. Same reasoning as `start`'s single reservation point.
    private func track(_ task: any TransferTask, as entry: (id: MediaID, partIndex: Int)) {
        inFlight[task.transferID] = entry
        startProgressPump()
    }

    /// Starts publishing progress, if it is not already running.
    private func startProgressPump() {
        guard progressPump == nil else { return }
        progressPump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.progressPublishInterval)
                // `guard let`, not `self?.`: a manager that has gone away must
                // end this loop rather than leave it waking four times a second
                // for the life of the process — the fault
                // `PhoneWatchConnectivityCoordinator`'s push loop had.
                guard !Task.isCancelled, let self else { return }
                guard await self.publishProgress() else {
                    self.progressPump = nil
                    return
                }
            }
        }
    }

    /// Applies everything the delegate has recorded since the last tick.
    ///
    /// Returns whether there is still anything worth watching. Stopping is
    /// decided by `inFlight` emptying rather than by the inbox running dry: a
    /// transfer's final sample can arrive after `finish` has already removed
    /// it, and an idle tick between chunks is not the end of anything.
    private func publishProgress() async -> Bool {
        for (taskID, sample) in progressInbox.drain() {
            await applyProgress(taskID: taskID, written: sample.written, expected: sample.expected)
        }
        return !inFlight.isEmpty
    }

    // MARK: - The transfer queue

    /// Puts a part in line for a slot, unless it is already in line.
    ///
    /// The part stays `.pending`, which is what the Downloads screen already
    /// draws as "Waiting" — a queued part and a part about to start look the same
    /// to a listener, and they should.
    private func enqueue(part index: Int, of id: MediaID, quality: StreamQuality) {
        guard !waiting.contains(where: { $0.id == id && $0.partIndex == index }) else { return }
        waiting.append((id, index, quality))
        // Only when a queue forms, not for every part that joins it. A
        // 74-track playlist wrote 71 of these in a row and buried everything
        // else in a device log; moving them to debug did not help, because
        // Xcode's console shows debug too (2026-09-26). `download(_:)` logs
        // each batch as one line already.
        guard waiting.count == 1 else { return }
        DownloadLog.session.info(
            """
            Downloads queuing behind \(self.activeTransferCount, privacy: .public) transfer(s)
            """
        )
    }

    /// Fills a freed slot with the next part in line.
    ///
    /// Called from every path that releases one — a completed transfer, a failed
    /// one, a cancelled one, and a request that could not be built. Missing any
    /// of those would leave the queue stalled with slots free, which looks
    /// exactly like downloads having silently stopped.
    ///
    /// Loops rather than starting one, because a part whose server has gone away
    /// is dropped without occupying the slot it was offered.
    private func startNextWaiting(limit: Int? = nil) async {
        while activeTransferCount < (limit ?? concurrencyLimit), !waiting.isEmpty {
            let next = waiting.removeFirst()
            // Re-resolved rather than stored: this may have been queued minutes
            // ago, behind a server the listener has since signed out of.
            guard let server = serversByKind[next.id.kind] else {
                DownloadLog.session.info(
                    "Queued part \(next.partIndex, privacy: .public) has no server; leaving it pending"
                )
                continue
            }
            // Still wanted? A part deleted or completed while it waited must not
            // be fetched now. `remove` and `cancel` purge the queue directly, but
            // a part completed by a task from a previous launch would not be.
            guard let manifest = await store.manifest(for: next.id),
                  let part = manifest.parts.first(where: { $0.index == next.partIndex }),
                  !part.state.isCompleted
            else { continue }

            await start(part: next.partIndex, of: next.id, quality: next.quality, server: server)
        }
    }

    /// Marks every part mid-start that `matches` as abandoned. See
    /// `abandonedStarts`.
    private func abandonStarts(where matches: (_ parsed: (id: MediaID, part: Int)) -> Bool) {
        for reservation in startingParts {
            guard let parsed = Self.parseTaskDescription(reservation), matches(parsed) else { continue }
            abandonedStarts.insert(reservation)
        }
    }

    /// Drops every queued part belonging to an item, for when it is cancelled or
    /// deleted. Returns whether anything was dropped.
    @discardableResult
    private func dequeueAll(of id: MediaID) -> Bool {
        let before = waiting.count
        waiting.removeAll { $0.id == id }
        return waiting.count != before
    }

    /// What to fetch an item as: the quality asked for, unless that is the
    /// original of a file this device cannot play and the server can convert
    /// it, in which case the playable MP3 (`StreamQuality.playable`).
    nonisolated static func downloadQuality(
        _ requested: StreamQuality,
        source: AudioQuality?,
        serverConverts: Bool
    ) -> StreamQuality {
        guard case .original = requested, serverConverts, source?.needsConversionToPlay == true else { return requested }
        return .playable
    }

    /// The quality a given server will actually honour.
    ///
    /// Asking Audiobookshelf to transcode does not produce a smaller file, it
    /// produces the same file — so the manifest records `.original`, which is
    /// what it will contain.
    private func resolvedQuality(for server: any MediaServer) async -> StreamQuality {
        guard await server.capabilities.supportsTranscoding else { return .original }
        return preferredQuality.streamQuality
    }

    // MARK: - Storage limit

    /// Protects a download from eviction, or stops protecting it.
    public func setKept(_ isKept: Bool, for id: MediaID) async {
        await setKept(isKept, for: [id])
    }

    /// Protects several downloads at once.
    ///
    /// Same reason `remove(_:)` and `download(_:)` take arrays: the single-id
    /// version persists the whole store and republishes `manifests` on every
    /// call, so pinning a selected album from the Downloads tab was one
    /// whole-store write per track.
    public func setKept(_ isKept: Bool, for ids: [MediaID]) async {
        guard !ids.isEmpty else { return }
        await store.setKept(isKept, for: ids)
        await refresh()
    }

    /// Deletes the oldest finished downloads until the limit is met.
    ///
    /// Run after something finishes and when the app becomes active, rather than
    /// when a write fails: the point is to stay under a ceiling the listener
    /// chose, not to react to a full disk.
    public func enforceStorageLimit() async {
        let doomed = DownloadEviction.candidates(
            manifests: await store.all(),
            limit: storageLimit.bytes,
            protecting: currentlyPlaying?(),
            listening: { [listeningState] in listeningState?($0) ?? .untouched }
        )
        guard !doomed.isEmpty else { return }

        for id in doomed {
            await store.remove(id)
            await onSourcesChanged?(id)
        }
        DownloadLog.session.info(
            "Evicted \(doomed.count, privacy: .public) download(s) to stay under \(self.storageLimit.title, privacy: .public)"
        )
        await refresh()
    }

    // MARK: - Retrying on request

    /// Restarts everything unfinished in one download, because the user asked.
    ///
    /// Distinct from `retryStalledDownloads`, which deliberately refuses to
    /// touch a part the *server* failed: a 404 or a rejected sign-in is a real
    /// answer, and hammering it automatically would be wrong. But that left a
    /// failed download with no way forward at all — the Downloads screen printed
    /// the reason and offered only Remove. This is the explicit second ask,
    /// which is why it clears the attempt budget as well as the state.
    ///
    /// Completed parts are left alone, so retrying a book that fetched eleven of
    /// twelve files costs one file rather than all twelve.
    /// What Retry refreshes a title from: the entry, which opens nothing on
    /// the server. A server that cannot look one up (Navidrome, which has no
    /// listening sessions to disturb) is asked for the playback item, as
    /// before. Nil when neither answers: offline or deleted is not a reason
    /// to stop the retry.
    private func describe(_ id: MediaID, on server: any MediaServer) async -> (title: String, subtitle: String?, album: String?)? {
        do {
            let entry = try await server.entry(for: id)
            return (entry.title, entry.subtitle, entry.album)
        } catch ServerError.notSupported {
            guard let item = try? await server.playbackItem(for: id) else { return nil }
            return (item.title, item.subtitle, item.album)
        } catch {
            return nil
        }
    }

    public func retry(_ id: MediaID) async {
        guard await store.manifest(for: id) != nil else { return }
        guard let server = serversByKind[id.kind] else {
            DownloadLog.session.error("Retry for \(id.description, privacy: .private(mask: .hash)) has no server")
            return
        }

        // `download(_:)` refreshes title/subtitle from a freshly resolved item
        // on every call, which is what let a mistitled manifest self-correct on
        // a re-download. `retry` used to skip this entirely — it never received
        // a `PlaybackItem` at all — so a manifest mistitled by an old bug (an
        // episode carrying its show's name) stayed mistitled forever if it was
        // resumed via the "Retry" swipe action instead of downloaded again from
        // the item's own screen. Best-effort: a server that cannot resolve the
        // id right now (offline, deleted) should not block retrying what is
        // already queued.
        //
        // **Nothing read before that round trip is written or trusted after
        // it** (pre-submission hardening CC8). This held the manifest across
        // it and saved the whole value back, then walked the parts as they
        // had been: a part that finished meanwhile went back to pending and
        // was fetched again, and a Keep set meanwhile was undone.
        //
        // **Not through `playbackItem`** (1.1 B2): on Audiobookshelf that is
        // `POST …/play`, a listening session, one per device, so a Retry
        // closed the session of whatever was playing. The same fault DL3
        // took out of Download and the podcast sweep.
        if let refreshed = await describe(id, on: server) {
            await store.update(id) { stored in
                stored.title = refreshed.title
                stored.subtitle = refreshed.subtitle
                stored.album = refreshed.album ?? stored.album
                return true
            }
        }

        // **And the files it names may no longer be the book's** (§3.91). A
        // part is asked for by index; if the server's files changed, the
        // index is somebody else's audio. `downloadItem` opens no session.
        if let stored = await store.manifest(for: id),
           let item = try? await server.downloadItem(for: stored.asMediaEntry) {
            _ = await startedAfresh(for: item, quality: stored.quality)
        }

        await store.resetAttempts(of: id)
        guard let manifest = await store.manifest(for: id) else { return }

        let live = await liveTaskDescriptions()
        let mark = withdrawalMark(for: id)
        for part in manifest.parts {
            // Asked of the store each time: starting the part before this one
            // awaited, and this one may have finished in the meantime.
            let state = await store.manifest(for: id)?.parts.first { $0.index == part.index }?.state
            guard let state else { break }
            if case .completed = state { continue }
            // Something already fetching does not need a second task; that is
            // how one download becomes two writing to the same file.
            guard !live.contains(Self.taskDescription(for: id, part: part.index)) else { continue }
            // Cancelled again while this retried: those parts stay cancelled.
            guard withdrawalMark(for: id) == mark else { break }
            _ = await store.updatePart(part.index, of: id, state: .pending)
            await start(part: part.index, of: id, quality: manifest.quality, server: server)
        }

        await refresh()
    }

    /// Stops a download that is running, keeping whatever it has already fetched.
    ///
    /// There was no way to do this at all: a 400MB book started by mistake, or
    /// on the wrong connection, could only be deleted — which throws away the
    /// bytes as well as stopping them, and on a home connection that is not a
    /// small thing to ask someone to pay for twice.
    ///
    /// So the transfers are cancelled *for their resume data*, and the parts are
    /// marked failed rather than pending. That distinction is the whole design:
    /// `retryStalledDownloads` deliberately restarts anything pending and
    /// deliberately leaves anything failed alone, so a cancelled download stays
    /// cancelled instead of being helpfully resumed two minutes later. Asking
    /// for it again through `retry` clears the state and picks up from the saved
    /// data.
    public func cancel(_ id: MediaID) async {
        // **Before the first `await`** (pre-submission hardening CC6, CC7).
        // While this waited for each task's resume data, a slot it freed went
        // to the next queued part, which could be this item's own: stopping a
        // book went on downloading it. And a part mid-start has no task for
        // the loop below to find.
        dequeueAll(of: id)
        abandonStarts { $0.id == id }
        withdrawals[id, default: 0] &+= 1

        guard let manifest = await store.manifest(for: id) else { return }

        for task in await engine.transfers() {
            guard Self.parseTaskDescription(task.label)?.id == id else { continue }
            let entry = inFlight.removeValue(forKey: task.transferID)
            let data = await task.cancelKeepingResumeData()
            guard let data, let entry else { continue }
            await store.saveResumeData(data, forPart: entry.partIndex, of: entry.id)
        }

        // Anything of this item's still queued for a slot was taken out of
        // the queue at the top; it is marked `failed(cancelled)` with
        // everything else below.

        for part in manifest.parts where !part.state.isCompleted {
            await store.updatePart(part.index, of: id, state: .failed(reason: Self.cancelledReason))
        }

        // Slots this item was holding now belong to whatever else is waiting.
        await startNextWaiting()
        await refresh()
        DownloadLog.session.info("Cancelled download, keeping what was already fetched")
    }

    /// What a cancelled part records as its reason.
    ///
    /// A constant because the Downloads screen reads it to tell a download the
    /// listener stopped from one the server refused — the first offers "Resume",
    /// the second "Retry", and they are not the same sentence.
    public nonisolated static let cancelledReason = "Cancelled"

    // MARK: - Recovering stalled downloads

    /// How long a part waits before being prodded again.
    public nonisolated static let retryInterval: TimeInterval = 120
    /// Attempts at *starting* a part before it is called failed.
    public nonisolated static let maximumStartAttempts = 3

    /// Adopts what a previous launch left running, restarts what stalled, and
    /// keeps checking every couple of minutes.
    ///
    /// Call when the app becomes active.
    public func resume() async {
        await adoptRunningTasks()
        await reviveInterruptedParts()
        await retryStalledDownloads()
        await enforceStorageLimit()
        startWatchdog()
    }

    /// Puts parts that failed because the connection did back in line
    /// (§3.91).
    ///
    /// **A dropped connection used to be for ever.** A transfer that broke
    /// with nothing to resume from, a 502 from a proxy, a file that arrived
    /// short: each stamped the part `.failed`, and the retry pass leaves
    /// `.failed` alone on purpose, because for a 404 or a cancelled download
    /// that is right. So one blip on a 38-file book left a hole nothing
    /// would ever fill, and the only notice was a caption on the Downloads
    /// tab. Those failures are marked as they happen
    /// (`DownloadPart.retriesLater`) and given another go here: when the app
    /// comes back to the screen, and whenever a server connects. Bounded as
    /// any start is, by `maximumStartAttempts` each time.
    ///
    /// Only with a server attached for the part's kind: reviving with none
    /// would only move "failed" to "waiting" on a phone with no signal.
    func reviveInterruptedParts() async {
        guard !serversByKind.isEmpty else { return }
        let revived = await store.reviveInterruptedParts()
        guard revived > 0 else { return }
        DownloadLog.session.info(
            "Trying \(revived, privacy: .public) part(s) again that failed when the connection did"
        )
    }

    /// Whether a response's status is the server or a proxy being briefly
    /// unable, not its answer about this file.
    nonisolated static func isTransientStatus(_ status: Int) -> Bool {
        status == 401 || status == 408 || status == 429 || status >= 500
    }

    /// Stops the periodic check. The background session carries on regardless —
    /// this only governs the prodding of parts that never started.
    public func suspend() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.retryInterval))
                guard !Task.isCancelled, let self else { return }
                await self.retryStalledDownloads()
            }
        }
    }

    /// Restarts parts that are queued with nothing actually fetching them.
    ///
    /// A part goes `pending` in several places — queued and never started,
    /// re-queued when the cellular setting rebuilt the session, marked pending
    /// again by `reconcile` when its file went missing — and until now nothing
    /// ever drove it from there. It simply read "Waiting" for ever.
    ///
    /// Only parts with no live task are touched, so this cannot start a second
    /// download of something already in flight.
    public func retryStalledDownloads() async {
        let live = await liveTaskDescriptions()
        var changed = false

        for manifest in await store.all() {
            let server = serversByKind[manifest.id.kind]
            // Counted and said once per item. After a relaunch the queue of
            // parts waiting for a slot is gone (it lives in memory), so every
            // one of them reads as stalled and is restarted, correctly; it
            // used to log a line each, 1,035 lines for one book in the
            // developer's log of 2026-09-27, burying everything else.
            var restarted: [Int] = []
            var highestAttempt = 0
            defer {
                if let first = restarted.first {
                    DownloadLog.session.info(
                        """
                        Restarting \(restarted.count, privacy: .public) stalled part(s) of \
                        \(manifest.parts.count, privacy: .public), from part \(first, privacy: .public) \
                        (\(manifest.id.kind.rawValue, privacy: .public) \
                        \(manifest.id.description, privacy: .private(mask: .hash))), \
                        attempts up to \(highestAttempt, privacy: .public)
                        """
                    )
                }
            }
            let mark = withdrawalMark(for: manifest.id)
            for listed in manifest.parts {
                // **Asked of the store at the moment of deciding**, not taken
                // from the list read before the loop: every part before this
                // one awaited, and this one may have finished meanwhile. Its
                // task has then left both the session's list and `inFlight`,
                // so the copy's `.downloading` was all there was to go on, and
                // a finished part was fetched again.
                guard let part = await store.manifest(for: manifest.id)?.parts.first(where: { $0.index == listed.index })
                else { break }
                let attempts = await store.attemptCount(forPart: part.index, of: manifest.id)
                guard withdrawalMark(for: manifest.id) == mark else { break }
                let action = Self.retryAction(
                    state: part.state,
                    attempts: attempts,
                    hasLiveTask: isFetching(part: part.index, of: manifest.id, live: live),
                    hasServer: server != nil
                )

                switch action {
                case .leave:
                    continue

                case .start:
                    guard let server else { continue }
                    restarted.append(part.index)
                    highestAttempt = max(highestAttempt, attempts + 1)
                    await start(part: part.index, of: manifest.id, quality: manifest.quality, server: server)
                    changed = true

                case .giveUp:
                    DownloadLog.session.error(
                        "Part \(part.index, privacy: .public) gave up after \(attempts, privacy: .public) attempts"
                    )
                    await store.updatePart(
                        part.index,
                        of: manifest.id,
                        state: .failed(
                            reason: CoreStrings.text("Couldn't start after \(Self.maximumStartAttempts) attempts.")
                        ),
                        // Starts fail when the server is off or out of
                        // reach; worth another round when it is back.
                        retriesLater: true
                    )
                    changed = true
                }
            }
        }

        if changed { await refresh() }
    }

    /// Whether anything in this process is fetching a part, or is about to: a
    /// task the session still lists, one being created, one whose completion
    /// has been delivered and not yet installed, or a place in the queue for a
    /// transfer slot.
    ///
    /// The queue counts because a part waiting behind the concurrency cap is
    /// not stalled. Leaving it out made every 120s sweep log "Restarting
    /// stalled part 0" for each queued part and then no-op inside `enqueue`,
    /// burying a real stall among a dozen identical lines (§5.1 item 17).
    ///
    /// The last two matter now that a `.downloading` part can be restarted.
    /// A finished task drops out of `session.allTasks` before its `finish`
    /// has run on this actor, and in that gap the part still reads
    /// `.downloading`; restarting it would fetch the whole file again.
    private func isFetching(part index: Int, of id: MediaID, live: Set<String>) -> Bool {
        let description = Self.taskDescription(for: id, part: index)
        return live.contains(description)
            || startingParts.contains(description)
            || installingParts.contains(description)
            || inFlight.values.contains { $0.id == id && $0.partIndex == index }
            || waiting.contains { $0.id == id && $0.partIndex == index }
    }

    /// What the retry pass should do with one part.
    ///
    /// Pulled out whole because it is the rule the feature *is*, and the loop
    /// around it needs a live background session that no test can have.
    nonisolated static func retryAction(
        state: DownloadPart.State,
        attempts: Int,
        hasLiveTask: Bool,
        hasServer: Bool,
        maximumAttempts: Int = maximumStartAttempts
    ) -> DownloadRetryAction {
        // Completed or already failed is not this pass's business: a failure
        // that a download reported is a real answer from the server, not a
        // start that never happened.
        //
        // **`.downloading` is, when nothing is fetching it.** That state is
        // written to disk as a transfer begins, so a process that ended
        // mid-transfer (the system reclaiming it, the listener swiping it away,
        // a crash) leaves the part claiming to download with no task behind it.
        // This used to return `.leave` for it, and nothing else ever moves a
        // part out of `.downloading`, so it sat at the same percentage for good:
        // an audiobook that "would not download all its files".
        switch state {
        case .pending, .downloading: break
        case .completed, .failed: return .leave
        }
        // Something is already fetching it. Starting a second task for the same
        // part is how one download becomes two writing over each other.
        guard !hasLiveTask else { return .leave }
        // Still connecting, or signed out. Waiting is honest; failing would
        // blame the download for the app not being ready, and would burn its
        // attempts before it ever had a server to ask.
        guard hasServer else { return .leave }
        return attempts < maximumAttempts ? .start : .giveUp
    }

    /// Rebuilds `inFlight` from the session's own tasks.
    ///
    /// A background session outlives the process, so after a relaunch its tasks
    /// are still running while `inFlight` is empty. Their callbacks then found
    /// nothing to attribute the file to and discarded it — a download that ran
    /// to completion and left nothing behind.
    private func adoptRunningTasks() async {
        let tasks = await engine.transfers()
        var adopted = 0
        for task in tasks {
            guard task.isLive else { continue }
            guard let parsed = Self.parseTaskDescription(task.label) else { continue }
            guard inFlight[task.transferID] == nil else { continue }
            track(task, as: (parsed.id, parsed.part))
            adopted += 1
        }
        if adopted > 0 {
            DownloadLog.session.info(
                "Adopted \(adopted, privacy: .public) download(s) still running from a previous launch"
            )
        }
    }

    /// Stops every transfer, keeping what each had already fetched.
    ///
    /// - Parameter keepingResumeData: pass `false` when the transfers being
    ///   stopped were permitted to use mobile data and no longer are. Resume
    ///   data embeds the **request** it was captured from, `allowsCellularAccess`
    ///   and all, and `downloadTask(withResumeData:)` takes no request to
    ///   override it with — so resuming one after the listener has switched
    ///   mobile downloads off would spend their allowance on a decision they
    ///   just reversed. Those parts start again instead, which costs only bytes
    ///   that will now be fetched over Wi-Fi.
    private func cancelPreservingResumeData(keepingResumeData: Bool = true) async {
        for task in await engine.transfers() {
            // Named by its description as well as by `inFlight`, for the same
            // reason as `attribute(taskID:taskDescription:)`: a task a previous
            // launch started may not have been adopted yet, and cancelling it
            // blind throws away every byte it had fetched.
            let named = Self.parseTaskDescription(task.label).map { (id: $0.id, partIndex: $0.part) }
            guard let entry = inFlight[task.transferID] ?? named else {
                task.cancel()
                continue
            }
            guard keepingResumeData else {
                task.cancel()
                await store.clearResumeData(forPart: entry.partIndex, of: entry.id)
                continue
            }
            guard let data = await task.cancelKeepingResumeData() else { continue }
            await store.saveResumeData(data, forPart: entry.partIndex, of: entry.id)
        }
    }

    private func liveTaskDescriptions() async -> Set<String> {
        let tasks = await engine.transfers()
        return Set(tasks.compactMap { $0.isLive ? $0.label : nil })
    }

    /// Identifies a task by both item and part.
    ///
    /// The index goes first so the split is unambiguous: a remote ID is an
    /// opaque string that may contain anything, including the separator.
    nonisolated static func taskDescription(for id: MediaID, part: Int) -> String {
        "\(part)#\(id.description)"
    }

    nonisolated static func parseTaskDescription(_ value: String?) -> (id: MediaID, part: Int)? {
        guard let value, let separator = value.firstIndex(of: "#") else { return nil }
        guard let part = Int(value[value.startIndex..<separator]) else { return nil }
        guard let id = MediaID(String(value[value.index(after: separator)...])) else { return nil }
        return (id, part)
    }

    /// Marks a downloaded part as not playable, and deletes the file, **when
    /// the file can be shown to be at fault**.
    ///
    /// Called when playback tried the file and it did not play. A download
    /// can complete perfectly and still be unplayable here: the server sends
    /// whatever container it holds, and "downloaded successfully" only ever
    /// meant the bytes arrived. Leaving such a part `.completed` would make
    /// the manifest keep offering audio that does not play, and every
    /// `localise` would swap it back under a listener who had just been
    /// recovered onto the stream.
    ///
    /// **But "it did not play" is not "the file is bad", and this deletes.**
    /// Until §3.98 the first was taken for the second with nothing checked,
    /// and on 2026-11-17 the audio service restarting under a paused book
    /// cost the listener the part they were in: 71 MB, complete, downloaded
    /// three days before, removed, and then not there to play an hour from
    /// home. So the file is looked at first (`FileVerdict`), and anything
    /// short of proof keeps it. Keeping a file that really is bad costs a
    /// moment's fall back to the stream each time it is played; deleting one
    /// that is good costs the listener their download where there is no
    /// stream.
    ///
    /// Marked failed rather than pending on purpose, for the same reason a
    /// cancelled download is: the watchdog restarts pending parts, and fetching
    /// the identical file again automatically would fail in exactly the same
    /// way. Retry is the user's to ask for, and it is offered on the Downloads
    /// screen.
    public func markUnplayable(part index: Int, of id: MediaID) async {
        guard let manifest = await store.manifest(for: id),
              let part = manifest.parts.first(where: { $0.index == index })
        else { return }

        let url = store.fileURL(for: id, part: part)
        let verdict = await FileVerdict.examine(url, expectedBytes: part.expectedBytes)
        guard verdict.condemns else {
            DownloadLog.session.error(
                "Part \(index, privacy: .public) of a completed download did not play, and its file is \(verdict.rawValue, privacy: .public); kept"
            )
            return
        }

        try? FileManager.default.removeItem(at: url)
        _ = await store.updatePart(
            index,
            of: id,
            state: .failed(reason: CoreStrings.text("This device couldn't play the downloaded file.")),
            downloadedBytes: 0,
            // A file that has gone is fetched again when a server is there to
            // fetch it from: nothing about it failed that would fail twice.
            retriesLater: verdict == .missing
        )
        DownloadLog.session.error(
            "Part \(index, privacy: .public) of a completed download would not play (\(verdict.rawValue, privacy: .public)); marked failed"
        )
        await refresh()
    }

    /// What can be said about a downloaded file that did not play, by
    /// looking at it and not at the player.
    enum FileVerdict: String, Sendable {
        /// Not there. Nothing to delete, and nothing to offer.
        case missing
        /// Not the length the server said it was sending.
        case short
        /// All there, and the system says it cannot play it.
        case undecodable
        /// All there, and the system says it can play it.
        case whole
        /// All there as far as can be told, and the system would not say.
        /// With the audio service gone, this is the answer.
        case unexamined

        /// Only what is shown to be bad. `unexamined` is kept: a file is not
        /// deleted for a question nobody could answer.
        var condemns: Bool {
            switch self {
            case .missing, .short, .undecodable: true
            case .whole, .unexamined: false
            }
        }

        static func examine(_ url: URL, expectedBytes: Int64?) async -> FileVerdict {
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
                return .missing
            }
            if let expectedBytes, expectedBytes > 0, size.int64Value < expectedBytes { return .short }
            if size.int64Value == 0 { return .short }
            #if canImport(AVFoundation)
            // A new asset, asked of the file, with no part in whatever the
            // player was doing. A thrown error is no answer, and is not
            // treated as one.
            guard let playable = try? await AVURLAsset(url: url).load(.isPlayable) else { return .unexamined }
            return playable ? .whole : .undecodable
            #else
            return .unexamined
            #endif
        }
    }

    static let repairedCondemnedPartsKey = "quietcast.downloads.repairedCondemnedParts.v1"

    /// Puts back in line the parts §3.98's fault deleted, once.
    ///
    /// The source fix stops a good file being deleted; it cannot bring back
    /// the ones already gone, and a part marked failed is left alone by every
    /// retry on purpose. What marks them out: the download **had completed**
    /// (`completedAt`), and a part of it is failed with nothing on disk. No
    /// transfer does that; only `markUnplayable` did. They are marked to be
    /// tried again, and `reviveInterruptedParts` fetches them the next time a
    /// server is attached. Once, because after this a part in that state was
    /// looked at before it was deleted.
    public func repairCondemnedParts(defaults: any KeyValueStore = PlatformDefaults.standard) async {
        guard !defaults.bool(forKey: Self.repairedCondemnedPartsKey) else { return }
        var repaired = 0
        for manifest in await store.all() where manifest.completedAt != nil {
            for part in manifest.parts where part.state.isFailed && !part.retriesLater {
                guard !FileManager.default.fileExists(atPath: store.fileURL(for: manifest.id, part: part).path) else { continue }
                _ = await store.updatePart(part.index, of: manifest.id, state: part.state, downloadedBytes: 0, retriesLater: true)
                repaired += 1
            }
        }
        defaults.set(true, forKey: Self.repairedCondemnedPartsKey)
        guard repaired > 0 else { return }
        DownloadLog.session.info(
            "\(repaired, privacy: .public) part(s) deleted after a playback failure will be downloaded again"
        )
        await refresh()
    }

    public func remove(_ id: MediaID) async {
        await remove([id])
    }

    /// Deletes several downloads as one operation.
    ///
    /// **Not a loop over `remove(_:)`, and that is the whole point.** Removing a
    /// 40-track album by calling the single-item version once per track
    /// published `manifests` forty times, each publish re-running
    /// `DownloadGrouping` and redrawing the album's row with one fewer track —
    /// so the row sat there counting itself down, 40, 39, 38, in front of the
    /// person who had just swiped it away. It was forty `reconcile()` passes
    /// and forty whole-store writes underneath that, too.
    ///
    /// The rows go **first**, in a single publish, and the disk and network
    /// cleanup happens behind them. Nobody needs to watch a file being deleted.
    public func remove(_ ids: [MediaID]) async {
        guard !ids.isEmpty else { return }
        let doomed = Set(ids)

        // Queued parts first: fetching one *after* its manifest is gone would
        // recreate the download the listener just deleted.
        waiting.removeAll { doomed.contains($0.id) }
        abandonStarts { doomed.contains($0.id) }
        for id in doomed { withdrawals[id, default: 0] &+= 1 }
        forget(ids)

        // Cancel anything still fetching for these items, or it would reinstate
        // files immediately after they were deleted.
        for (taskID, entry) in inFlight where doomed.contains(entry.id) {
            inFlight.removeValue(forKey: taskID)
        }
        // One pass over the session's tasks, not one per id — `allTasks` is an
        // await, and asking it forty times is forty round trips to the session.
        let tasks = await engine.transfers()
        var stopped = 0
        for task in tasks where inFlight[task.transferID] == nil {
            guard let parsed = Self.parseTaskDescription(task.label),
                  doomed.contains(parsed.id)
            else { continue }
            removedTaskIDs.insert(task.transferID)
            task.cancel()
            stopped += 1
        }
        // Said, because it was not: a removal logged nothing, and the only
        // trace of one in the developer's log (2026-09-27) was its cancelled
        // tasks reporting "finished before it was adopted", which reads as a
        // fault in the relaunch path rather than as a listener's decision.
        DownloadLog.session.info(
            "Removed \(ids.count, privacy: .public) download(s), stopped \(stopped, privacy: .public) transfer(s)"
        )

        await store.remove(ids)
        // Slots freed by the cancellations above go to whatever else is queued.
        await startNextWaiting()
        // Sets `bytesOnDisk` and `orphanedBytes` to what is genuinely there, and
        // puts back anything the store somehow failed to delete — which is the
        // honest outcome, and the reason `forget` alone is not the whole job.
        await refresh()
        // Whatever is playing must stop reading files that no longer exist.
        for id in ids { await onSourcesChanged?(id) }
    }

    /// Drops downloads from what the screens are showing, without touching disk.
    ///
    /// The optimistic half of `remove(_:)`, exposed so a caller can put it
    /// inside `withAnimation` — the deletion itself is `async`, and a mutation
    /// behind an `await` cannot be animated by the view that asked for it.
    ///
    /// **Only ever a prelude to a real removal.** `remove(_:)` calls this itself,
    /// so calling it first is idempotent rather than a second code path, and the
    /// `refresh()` at the end of the removal is what makes any disagreement
    /// between this and the disk resolve towards the disk.
    public func forget(_ ids: [MediaID]) {
        let doomed = Set(ids)
        // Subtracted in the same publish as the rows, so the footer's total does
        // not lag a swipe by however long deleting the files takes.
        // `totalBytesOnDisk` is this same sum, so this is exact rather than an
        // estimate that would visibly snap when `refresh()` lands.
        let removedBytes = manifests
            .filter { doomed.contains($0.id) }
            .reduce(Int64(0)) { $0 + $1.downloadedBytes }
        manifests.removeAll { doomed.contains($0.id) }
        bytesOnDisk = max(0, bytesOnDisk - removedBytes)
    }

    public func removeAll() async {
        waiting.removeAll()
        abandonStarts { _ in true }
        withdrawalsOfEverything &+= 1
        let tasks = await engine.transfers()
        tasks.forEach { $0.cancel() }
        inFlight.removeAll()
        // Nothing is waiting for anything any more. Left in place, the queue
        // would start re-fetching items whose manifests had just been deleted.
        waiting.removeAll()
        await store.removeAll()
        await refresh()
    }

    /// Builds a playable item purely from what is on disk.
    ///
    /// No server involved: the whole point of a downloads screen is that it
    /// works when nothing is reachable.
    public func offlineItem(for id: MediaID) async -> PlaybackItem? {
        guard let manifest = await store.manifest(for: id) else { return nil }

        let directory = store.directory(for: id)

        // **Built from the parts that are actually on disk, not only from a
        // book that is whole.** This used to demand `state.isPlayableOffline`,
        // which is true only for `.completed`, so the moment a single part went
        // missing — `reconcile` marking it pending when its file vanished, a
        // background transfer that never finished, a part failed on a weak
        // connection — the entire book stopped being resolvable offline and
        // every caller fell through to the server. In a tunnel that meant a
        // fully-paid-for, 11-hours-on-disk audiobook would not play at all and
        // hung on `waitsForConnectivity` instead (§3.58's report, reopened: a
        // Harry Potter book missing two of thirty-eight parts, resuming at a
        // part that *was* present, routed to the server and sat silent). The
        // `.partial` state's own contract has always been "plays the parts it
        // has"; nothing honoured it.
        //
        // Each present part keeps its real `startOffset`, so positions,
        // chapters and the scrubber stay absolute-correct even across a hole —
        // `Timeline.locate` binary-searches offsets and `part(after:)` walks
        // array order, so a missing part in the middle is simply skipped rather
        // than breaking the walk. A file-existence check per part is the belt
        // to `reconcile`'s braces: a manifest that still says `.completed` for a
        // part whose file is gone must not hand `AVPlayer` a dead URL.
        let localParts = manifest.parts
            .filter { $0.state.isCompleted }
            .filter { FileManager.default.fileExists(atPath: directory.appending(path: $0.fileName).path) }
        guard !localParts.isEmpty else { return nil }

        let timeline = Timeline(parts: localParts.map { part in
            Timeline.Part(
                index: part.index,
                startOffset: part.startOffset,
                duration: part.duration,
                source: .local(directory.appending(path: part.fileName))
            )
        })

        var item = PlaybackItem(
            id: id,
            title: manifest.title,
            subtitle: manifest.subtitle,
            // `manifest.artwork`, which prefers the cover on disk. The
            // remote URL is a URL to a server, and the whole reason this
            // method exists is that there may not be one.
            artwork: manifest.artwork,
            duration: timeline.duration,
            timeline: timeline,
            // Captured at pin time, because the server is the only place they
            // come from and this path exists for when there isn't one.
            chapters: manifest.chapters,
            // Only when the file on disk really is the server's own — see
            // `DownloadManifest.offlineQuality`.
            quality: manifest.offlineQuality
        )
        item.album = manifest.album
        item.replayGain = manifest.replayGain
        // Said when parts are missing, so the player knows the book is longer
        // than what it was handed: the end of the last file here is not the
        // end of the book, and must never be reported as one (§3.91).
        if localParts.count < manifest.parts.count {
            item.wholeDuration = manifest.parts.map { $0.startOffset + $0.duration }.max()
        }
        return item
    }

    /// Forgets the signed resume records of one server's downloads, when that
    /// server is removed. See `DownloadStore.discardResumeData(forServer:)`.
    ///
    /// **And every transfer still running on that server** (pre-submission
    /// hardening CR1). Each holds a request signed with the sign-in that has
    /// just been forgotten; left running, it went on using it, and if it
    /// dropped, the failure wrote a fresh resume file holding that request,
    /// which nothing would ever consume with the server gone. The transfers
    /// are stopped without resume data and their parts left pending, so the
    /// same server signed in again picks them up with a new request.
    public func discardResumeData(forServer serverID: UUID) async {
        // `start` reads `forgottenServers` after each of its awaits, so this
        // also stops a part of this server's that is mid-start.
        forgottenServers.insert(serverID)
        var stopped: [(id: MediaID, part: Int)] = []
        for task in await engine.transfers() {
            guard let named = Self.parseTaskDescription(task.label),
                  named.id.serverID == serverID
            else { continue }
            inFlight.removeValue(forKey: task.transferID)
            // Its callbacks are then quiet: nothing to record, nothing to keep.
            removedTaskIDs.insert(task.transferID)
            task.cancel()
            stopped.append((named.id, named.part))
        }
        waiting.removeAll { $0.id.serverID == serverID }
        for entry in stopped {
            await store.updatePart(entry.part, of: entry.id, state: .pending)
        }
        await store.discardResumeData(forServer: serverID)
        if !stopped.isEmpty {
            DownloadLog.session.info(
                "Stopped \(stopped.count, privacy: .public) transfer(s) for a removed server"
            )
            await startNextWaiting()
            await refresh()
        }
    }

    /// Servers removed while this process has been running, whose transfers
    /// must leave nothing signed behind. Cleared when the same server is
    /// attached again. See `discardResumeData(forServer:)`.
    @ObservationIgnored private var forgottenServers: Set<UUID> = []

    /// Swaps completed parts into a timeline so playback reads from disk.
    public func localise(_ item: PlaybackItem) async -> PlaybackItem {
        guard let manifest = await store.manifest(for: item.id) else { return item }
        let directory = store.directory(for: item.id)

        // A memberwise copy with the one field changed. Written out by hand it
        // would silently drop every field added to `PlaybackItem` after it —
        // `quality` was the first, and would have vanished the moment a
        // downloaded track was played.
        // Files from a book whose parts have since changed on the server are
        // not this timeline's parts: the server's stream plays instead, and
        // the next download or Retry starts the download again (§3.91).
        guard manifest.matches(item.timeline) else {
            DownloadLog.session.error(
                "A download no longer matches its item on the server; streaming it instead"
            )
            return item
        }
        var localised = item
        localised.timeline = manifest.localisedTimeline(item.timeline, directory: directory)
        return localised
    }
}

// MARK: - TransferEngineDelegate

extension DownloadManager: TransferEngineDelegate {

    /// Redirects and TLS trust are answered by the engine itself, by the rules
    /// every other request follows: `BackgroundTransferEngine`.
    public nonisolated func transferFinished(_ id: Int, label: String?, file location: URL, response: TransferResponse) {
        let taskID = id
        let taskDescription = label

        // A download task "finishes" for any completed response, including 401
        // and 404 — and hands over the error body as if it were the file. Saving
        // that produced 28-byte "audio files" marked as downloaded, which is
        // worse than failing: the app then believed it could play offline.
        let status = response.status
        DownloadLog.session.info(
            "Task \(taskID, privacy: .public) finished with status \(status, privacy: .public)"
        )
        guard (200..<300).contains(status) else {
            // A 403 from Audiobookshelf's per-file download route is the
            // server's own "this account may not download" (C2), not an
            // expired sign-in.
            let reason = switch status {
            case 401: CoreStrings.text("Sign-in expired.")
            case 403: CoreStrings.text("Your server doesn't allow this account to download.")
            default: CoreStrings.text("Server returned \(status).")
            }
            deliveries.track(Task { @MainActor in
                await self.fail(
                    taskID: taskID,
                    taskDescription: taskDescription,
                    reason: reason,
                    retriesLater: Self.isTransientStatus(status),
                    isRefusedSignIn: status == 401
                )
            })
            return
        }

        // The temporary file is deleted when this returns, so it has to be moved
        // synchronously rather than inside a Task.
        let moved = FileManager.default.temporaryDirectory
            .appending(path: "quietcast-download-\(taskID)")
        try? FileManager.default.removeItem(at: moved)
        try? FileManager.default.moveItem(at: location, to: moved)

        // The container type, so AVFoundation can decode it. Preferred from the
        // server's own filename, then the MIME type, because a URL path can be
        // an opaque file ID with no extension at all — which is exactly what
        // Audiobookshelf returns.
        let fileExtension = Self.audioExtension(
            suggested: response.suggestedFilename,
            mimeType: response.mimeType,
            url: response.url
        )

        // How long the server said the whole file was, when it said anything.
        //
        let expectedBytes = Self.wholeFileBytes(
            status: status,
            expectedContentLength: response.expectedContentLength,
            contentRange: response.contentRange
        )

        deliveries.track(Task { @MainActor in
            await self.finish(
                taskID: taskID,
                taskDescription: taskDescription,
                temporaryFile: moved,
                fileExtension: fileExtension,
                expectedBytes: expectedBytes
            )
        })
    }

    /// How long the server said the *whole* file was, or `nil` when it did not
    /// say anything this can be checked against.
    ///
    /// **A 206 needs its own answer rather than being skipped, and that is not
    /// a refinement — it is the case that matters most.** A resumed transfer is
    /// by definition one that was already interrupted once, so its file is
    /// assembled from two pieces and is the likeliest in the library to be
    /// wrong. `expectedContentLength` on a 206 is the *remainder*, so checking
    /// an installed file against it would fail every resume — but the total is
    /// sitting right there in `Content-Range: bytes 4000-9999/10000`, after the
    /// slash. Reading it turns the least verifiable download into a fully
    /// verified one.
    ///
    /// What still cannot be checked: **a transcoded stream sends no length at
    /// all** (`-1`), because the server does not know one until it has finished
    /// encoding. That is simultaneously the transfer most likely to arrive
    /// short and the only one no size check can catch, which is why the
    /// playback side has to cope as well.
    ///
    /// Deliberately not read from the manifest's `expectedBytes`, which is
    /// whatever the last transfer of that part recorded and may describe a
    /// different quality entirely.
    nonisolated static func wholeFileBytes(
        status: Int,
        expectedContentLength: Int64,
        contentRange: String? = nil
    ) -> Int64? {
        if status == 206 { return Self.totalBytes(inContentRange: contentRange) }
        guard status == 200, expectedContentLength > 0 else { return nil }
        return expectedContentLength
    }

    /// The total after the slash in `bytes <start>-<end>/<total>`.
    ///
    /// `*` is legal there and means the server will not say, which is a `nil`
    /// like any other rather than something to guess at.
    nonisolated static func totalBytes(inContentRange header: String?) -> Int64? {
        guard let header,
              let slash = header.lastIndex(of: "/")
        else { return nil }
        let total = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard let value = Int64(total), value > 0 else { return nil }
        return value
    }

    /// Whether what landed is less than the server said it would send.
    ///
    /// A server that said nothing measurable cannot be contradicted, so an
    /// absent expectation is not evidence of a short file. Erring the other way
    /// would refuse every transcoded download in the app, since those carry no
    /// length at all.
    nonisolated static func isIncomplete(installedBytes: Int64, wholeFileBytes: Int64?) -> Bool {
        guard let wholeFileBytes else { return false }
        return installedBytes < wholeFileBytes
    }

    public nonisolated func transferWrote(_ id: Int, total: Int64, expected: Int64?) {
        // **No `Task` here, deliberately.** This runs on the session's delegate
        // queue once per chunk written and has to stay cheap enough to be
        // called hundreds of times a second; `progressInbox` explains what
        // spawning one per callback cost. A lock and one struct assignment.
        progressInbox.record(taskID: id, written: total, expected: expected)
    }

    /// The session has been invalidated and will never run another task.
    ///
    /// Nothing in this app invalidates it any more — see `hasInvalidatedSession`
    /// for why it must not — so reaching here means something new has started
    /// doing so, and every download from this point on will silently do nothing.
    public nonisolated func transferEngineInvalidated(detail: String) {
        Task { @MainActor in
            self.hasInvalidatedSession = true
            DownloadLog.session.error(
                "Download session was invalidated (\(detail, privacy: .public)); no further download can start"
            )
        }
    }

    /// The engine logs the error by its shape and hands back whatever was
    /// already fetched: dropping it means starting a part-finished audiobook
    /// part from zero.
    public nonisolated func transferFailed(_ id: Int, label: String?, reason: String?, resumeData: Data?) {
        deliveries.track(Task { @MainActor in
            // The transfer itself broke: the connection, never the server's
            // answer about the file.
            await self.fail(
                taskID: id,
                taskDescription: label,
                reason: reason,
                resumeData: resumeData,
                retriesLater: true
            )
        })
    }

    /// Every event the system was holding for this session has been handed
    /// over. See `finishBackgroundEvents`.
    public nonisolated func transferEngineFinishedBackgroundEvents() {
        Task { @MainActor in await self.finishBackgroundEvents() }
    }

    // MARK: - Relaunched for the session

    /// Keeps the completion handler iOS passes when it wakes the app to deliver
    /// this session's events. Returns `false` for a session that is not this
    /// manager's, which the caller must then complete itself.
    ///
    /// **Nothing used to receive it.** The app had no
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`,
    /// so iOS woke the process, delivered the results and was never told the
    /// work was done. Worse, nothing started the *next* part while it was
    /// awake: only three parts are handed to the session at once, and the rest
    /// wait in `waiting`, which exists only in memory. So a twelve-file book
    /// fetched three files in the background and then sat "Waiting" until the
    /// app was next opened.
    @discardableResult
    public func handleBackgroundEvents(forSession identifier: String, completion: @escaping () -> Void) -> Bool {
        guard identifier == sessionIdentifier else { return false }
        // A second wake before the first finished: the first handler must
        // still be called, or iOS goes on waiting for it.
        backgroundEventsCompletion?()
        backgroundEventsCompletion = completion
        DownloadLog.session.info("Woken to deliver background download events")
        return true
    }

    /// Installs what was delivered, starts the next parts, and only then tells
    /// iOS the app is done.
    ///
    /// In that order because calling the handler is what lets iOS suspend the
    /// process again: called first, a file could be left half-moved and the
    /// next part never requested. Not calling it at all is what happened before.
    func finishBackgroundEvents() async {
        await deliveries.waitForAll()
        await onBackgroundEventsDelivered?()
        let completion = backgroundEventsCompletion
        backgroundEventsCompletion = nil
        completion?()
        if completion != nil {
            DownloadLog.session.info("Finished handling background download events")
        }
    }

    // MARK: - Delegate follow-through

    /// A transfer has ended. Installs what it fetched, then frees its slot.
    ///
    /// Split from `install` for one reason: the slot must be handed on from
    /// **every** exit, and `install` has four. A `defer` cannot do it — `await`
    /// is not allowed in one — and adding the call to each `return` is how a
    /// later fifth exit silently stalls a queue of sixty with three slots free,
    /// which is indistinguishable from downloads having stopped for good.
    func finish(
        taskID: Int,
        taskDescription: String?,
        temporaryFile: URL,
        fileExtension: String?,
        expectedBytes: Int64?
    ) async {
        // Finished in the moment between a removal cancelling it and the
        // cancellation landing: the download it belonged to is gone.
        if removedTaskIDs.remove(taskID) != nil {
            try? FileManager.default.removeItem(at: temporaryFile)
            return
        }
        guard let entry = attribute(taskID: taskID, taskDescription: taskDescription) else {
            // Neither tracked nor named: a task from a build before the part
            // index went into its description. Nothing can say where it goes.
            DownloadLog.session.error(
                "Task \(taskID, privacy: .public) completed but names no part; file discarded"
            )
            try? FileManager.default.removeItem(at: temporaryFile)
            return
        }

        let installing = Self.taskDescription(for: entry.id, part: entry.partIndex)
        installingParts.insert(installing)
        await install(
            entry: entry,
            temporaryFile: temporaryFile,
            fileExtension: fileExtension,
            expectedBytes: expectedBytes
        )
        installingParts.remove(installing)
        await startNextWaiting()
    }

    /// Which part a finished task was fetching.
    ///
    /// **`inFlight` first, then the task's own description, and the second is
    /// not a fallback for an edge case.** A background session outlives the
    /// process, and iOS relaunches the app to hand over whatever finished while
    /// it was gone. The session is recreated in `init`, so those callbacks
    /// arrive at launch, while `inFlight` is still empty: `adoptRunningTasks`
    /// only runs from `resume()`, after every server has connected. Answering
    /// from `inFlight` alone discarded every file that finished while the app
    /// was not running, and left its part `.downloading` for good. That is
    /// precisely the transfer a background session exists for, and a
    /// many-file audiobook is made of them.
    ///
    /// The description is written by `start` on every task and names both the
    /// item and the part, so it is as good an answer as `inFlight`.
    private func attribute(taskID: Int, taskDescription: String?) -> (id: MediaID, partIndex: Int)? {
        if let tracked = inFlight.removeValue(forKey: taskID) { return tracked }
        guard let parsed = Self.parseTaskDescription(taskDescription) else { return nil }
        DownloadLog.session.info(
            "Task \(taskID, privacy: .public) finished before it was adopted; attributed from its description"
        )
        return (parsed.id, parsed.part)
    }

    private func install(
        entry: (id: MediaID, partIndex: Int),
        temporaryFile: URL,
        fileExtension: String?,
        expectedBytes: Int64?
    ) async {
        guard let manifest = await store.manifest(for: entry.id),
              let part = manifest.parts.first(where: { $0.index == entry.partIndex })
        else {
            // Deleted while it downloaded. The file is ours, in a temporary
            // directory nothing else sweeps, and as large as the download
            // (CC7).
            try? FileManager.default.removeItem(at: temporaryFile)
            return
        }

        // A sibling task got there first. `start` now refuses to create the
        // duplicate that causes this, but a pair started before that guard
        // existed still outlives the fix inside a background session — those
        // tasks survive relaunches — and the loser must not overwrite the file
        // the winner installed. It may be open in `AVPlayer` this second:
        // `adoptSources` swaps playback onto a completed download the instant
        // it lands, so the second install writes over a file being read.
        guard !part.state.isCompleted else {
            DownloadLog.session.info(
                "Part \(entry.partIndex, privacy: .public) was already installed by another task; discarding the duplicate"
            )
            try? FileManager.default.removeItem(at: temporaryFile)
            return
        }

        do {
            let installed = try await store.install(
                temporaryFile: temporaryFile,
                for: entry.id,
                part: part,
                fileExtension: fileExtension
            )
            let bytes = installed.bytes
            await store.updateFileName(installed.fileName, forPart: entry.partIndex, of: entry.id)

            // Belt and braces: no real audio file is a few hundred bytes. If one
            // arrives, something answered that was not the file.
            guard bytes > Self.minimumPlausibleAudioBytes else {
                await store.updatePart(
                    entry.partIndex,
                    of: entry.id,
                    state: .failed(reason: CoreStrings.text("The server sent an empty file."))
                )
                await refresh()
                return
            }

            // **"The bytes arrived" was never "all the bytes arrived."**
            //
            // A download task reports success for any response that reached a
            // clean end, and a transcode that died part-way through — or a
            // connection the server closed tidily — reaches one. What lands is
            // a short file with its container header intact, so it still
            // declares the full duration and passes every check above: the
            // scrubber shows the whole track and only the audio is missing.
            // `AVPlayer` then plays to where the data stops and posts
            // `failedToPlayToEndTime` rather than an end-of-item, which is what
            // froze an album a minute short of the end of a track. Fail it
            // here, where it can still be retried, rather than letting the
            // manifest promise audio it does not hold.
            if let expectedBytes,
               Self.isIncomplete(installedBytes: bytes, wholeFileBytes: expectedBytes) {
                DownloadLog.session.error(
                    """
                    Part \(entry.partIndex, privacy: .public) installed \
                    \(bytes, privacy: .public) bytes of the \
                    \(expectedBytes, privacy: .public) the server said it would send; \
                    treating it as incomplete
                    """
                )
                await store.updatePart(
                    entry.partIndex,
                    of: entry.id,
                    state: .failed(reason: CoreStrings.text("The download stopped before the file was complete.")),
                    retriesLater: true
                )
                await refresh()
                return
            }

            await store.updatePart(
                entry.partIndex,
                of: entry.id,
                state: .completed,
                downloadedBytes: bytes
            )
            DownloadLog.session.info(
                "Installed part \(entry.partIndex, privacy: .public) as \(installed.fileName, privacy: .public), \(bytes, privacy: .public) bytes"
            )
            // Whatever it resumed from has been consumed by the file now on disk.
            await store.clearResumeData(forPart: entry.partIndex, of: entry.id)
            await onSourcesChanged?(entry.id)
            // Something just got bigger, so this is the moment the limit can
            // start to bite.
            await enforceStorageLimit()
        } catch {
            await store.updatePart(
                entry.partIndex,
                of: entry.id,
                state: .failed(reason: CoreStrings.text("Couldn't save the file.")),
                // A full disk, most likely; worth another go once it is not.
                retriesLater: true
            )
        }
        await refresh()
    }

    /// Applies one coalesced progress sample. Called from `publishProgress` on
    /// a timer, never from the delegate callback — see `progressInbox`.
    private func applyProgress(taskID: Int, written: Int64, expected: Int64?) async {
        guard let entry = inFlight[taskID] else { return }
        let fraction = expected.map { Double(written) / Double($0) } ?? 0
        let updated = await store.updatePart(
            entry.partIndex,
            of: entry.id,
            state: .downloading(fractionCompleted: min(1, fraction)),
            downloadedBytes: written,
            expectedBytes: expected
        )

        // **The one manifest that changed, in place.** This was
        // `manifests = await store.all()`, which on *every progress callback of
        // every active transfer* — a few times a second, per download — crossed
        // to the store actor and rebuilt the entire array, copying every
        // manifest to change one field of one of them. `updatePart` already
        // returns exactly the manifest it changed; nothing had to be re-read.
        //
        // Stated plainly because it is easy to expect more of this than it
        // gives: under `@Observable`, writing one element still notifies
        // everything observing `manifests`. What this removes is the actor hop
        // and the whole-array rebuild, not the notification. The notification's
        // own cost is what §3.28 dealt with, by not embedding this array in a
        // navigation value.
        guard let updated else { return }
        if let index = manifests.firstIndex(where: { $0.id == updated.id }) {
            manifests[index] = updated
        } else {
            // A manifest this manager has not seen — a download adopted from a
            // previous launch, most likely. Fall back to a full read rather
            // than silently dropping its progress.
            manifests = await store.all()
        }
    }

    func fail(
        taskID: Int,
        taskDescription: String?,
        reason: String?,
        resumeData: Data? = nil,
        retriesLater: Bool = false,
        isRefusedSignIn: Bool = false
    ) async {
        // Cancelled by a removal: there is nothing left to record it against.
        if removedTaskIDs.remove(taskID) != nil { return }
        guard let entry = attribute(taskID: taskID, taskDescription: taskDescription) else { return }
        // Same rule as `finish`: the slot is released on every path out of this,
        // including the cancellation `return` below.
        await recordFailure(
            taskID: taskID, entry: entry, reason: reason, resumeData: resumeData, retriesLater: retriesLater
        )
        // **A request handed to the system can wait past the hour its token
        // is good for** (§3.100). Asked for again at once with a new one, one
        // time for each part; a second refusal is the server's answer.
        if isRefusedSignIn,
           signedAgain.insert(Self.taskDescription(for: entry.id, part: entry.partIndex)).inserted {
            await store.updatePart(entry.partIndex, of: entry.id, state: .pending)
            await refresh()
            await retryStalledDownloads()
        }
        await startNextWaiting()
    }

    private func recordFailure(
        taskID: Int,
        entry: (id: MediaID, partIndex: Int),
        reason: String?,
        resumeData: Data?,
        retriesLater: Bool
    ) async {
        // Never for a server that has been removed: the resume data is the
        // request, signed with the sign-in just forgotten (CR1).
        if let resumeData, !forgottenServers.contains(entry.id.serverID) {
            await store.saveResumeData(resumeData, forPart: entry.partIndex, of: entry.id)
            // **Resume data means the transfer started and fetched something**,
            // so this was not one of the failed starts the budget of
            // `maximumStartAttempts` counts. Leaving it spent meant a large
            // audiobook file on a weak connection was stamped "Couldn't start
            // after 3 attempts" on its third drop, however far it had got, and
            // only a manual retry could clear that.
            await store.resetAttempts(forPart: entry.partIndex, of: entry.id)
            DownloadLog.session.info(
                "Kept \(resumeData.count, privacy: .public) bytes of resume data for part \(entry.partIndex, privacy: .public)"
            )
        }

        guard let reason else {
            DownloadLog.session.info("Task \(taskID, privacy: .public) cancelled")
            return
        }
        // The reason is the sentence the listener reads, and a `URLError`'s
        // can name the host, so it is private; the delegate logs the error's
        // shape in the clear as it arrives.
        DownloadLog.session.error(
            "Task \(taskID, privacy: .public) failed: \(reason, privacy: .private)"
        )
        // Resumable means this is worth another go rather than an answer: left
        // pending, the retry pass picks it up and continues from the saved data.
        let state: DownloadPart.State = resumeData == nil ? .failed(reason: reason) : .pending
        await store.updatePart(entry.partIndex, of: entry.id, state: state, retriesLater: retriesLater)
        await refresh()
    }
}

extension DownloadManager {
    /// Picks a file extension AVFoundation will recognise.
    nonisolated static func audioExtension(
        suggested: String?,
        mimeType: String?,
        url: URL?
    ) -> String? {
        let known: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "ogg", "opus", "wav", "mp4"]

        if let suggested {
            let candidate = (suggested as NSString).pathExtension.lowercased()
            if known.contains(candidate) { return candidate }
        }
        if let url {
            let candidate = url.pathExtension.lowercased()
            if known.contains(candidate) { return candidate }
        }
        return mimeType.flatMap { mime in
            switch mime.lowercased() {
            case "audio/mpeg", "audio/mp3": "mp3"
            case "audio/mp4", "audio/x-m4a", "audio/aac": "m4a"
            case "audio/x-m4b": "m4b"
            case "audio/flac", "audio/x-flac": "flac"
            case "audio/ogg", "application/ogg": "ogg"
            case "audio/opus": "opus"
            case "audio/wav", "audio/x-wav": "wav"
            default: nil
            }
        }
    }
}

/// What queuing a collection did.
public struct CollectionQueueResult: Equatable, Sendable {
    /// Items handed to the download queue.
    public var queued = 0
    /// Items the server could not resolve, so nothing was queued for them.
    public var unresolved = 0
    /// Nothing was attempted, because starting a download needs QuietCast Pro.
    public var refused = false

    public init(queued: Int = 0, unresolved: Int = 0, refused: Bool = false) {
        self.queued = queued
        self.unresolved = unresolved
        self.refused = refused
    }

    /// Nothing queued and something unresolved is the server not answering;
    /// nothing queued and nothing unresolved is everything already being here.
    public var outcome: DownloadRequestOutcome {
        if refused { return .needsPro }
        if queued > 0 { return .queued(queued) }
        return unresolved > 0 ? .unreachable : .nothingNeeded
    }
}

/// Who is asking for a download.
public enum DownloadRequestSource: Sendable, Equatable {
    /// A tap.
    case listener
    /// The podcast sweep, fetching new episodes with nobody watching.
    case automatic
}

/// What a Download tap did, so the screen can say so.
public enum DownloadRequestOutcome: Equatable, Sendable {
    case removed
    case queued(Int)
    /// Everything was already on the device.
    case nothingNeeded
    /// The server could not say what to fetch.
    case unreachable
    /// Nothing was started: the free downloads are used up, and this needs
    /// QuietCast Pro. The screen's answer is the paywall, not an error.
    case needsPro
}

/// What the retry pass decided about one part.
public enum DownloadRetryAction: Equatable, Sendable {
    case leave
    case start
    case giveUp
}

enum DownloadLog {
    static let session = QuietLog(category: "downloads")
}

/// The newest byte count for each live transfer, waiting to be shown.
///
/// A plain lock rather than an actor, and that is the whole point: the writer
/// is `URLSession`'s delegate queue calling in once per chunk, and an actor hop
/// per call is exactly the cost this exists to avoid. See
/// `DownloadManager.progressInbox`.
///
/// Only the newest sample per task is kept. A byte count that has been
/// superseded has nothing left to say, so a burst of forty callbacks between
/// two ticks collapses to the one number the screen would have shown anyway.
final class DownloadProgressInbox: @unchecked Sendable {
    struct Sample {
        let written: Int64
        /// `nil` when the server did not say how long the file is — a
        /// transcode, which cannot know until it has finished encoding.
        let expected: Int64?
    }

    private let lock = NSLock()
    private var samples: [Int: Sample] = [:]

    func record(taskID: Int, written: Int64, expected: Int64?) {
        lock.lock()
        defer { lock.unlock() }
        samples[taskID] = Sample(written: written, expected: expected)
    }

    /// Takes everything recorded since the last call, leaving the inbox empty.
    func drain() -> [Int: Sample] {
        lock.lock()
        defer { lock.unlock() }
        let drained = samples
        samples.removeAll(keepingCapacity: true)
        return drained
    }
}

/// The tasks that are installing or recording what a transfer delivered.
///
/// Written from the session's delegate queue and awaited on the main actor, so
/// a lock rather than actor state, as with `DownloadProgressInbox`.
final class PendingDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    func track(_ task: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        tasks.append(task)
    }

    /// Waits until nothing is outstanding, including anything tracked while
    /// waiting.
    func waitForAll() async {
        while let batch = take(), !batch.isEmpty {
            for task in batch { await task.value }
        }
    }

    private func take() -> [Task<Void, Never>]? {
        lock.lock()
        defer { lock.unlock() }
        let taken = tasks
        tasks.removeAll()
        return taken
    }
}

/// Shortens an error for a manifest, which shows one line per part.
enum DownloadErrorText {
    /// Whether a request that could not be built failed for the
    /// connection's sake: anything but the server's own refusal.
    static func isWorthRetrying(_ error: Error) -> Bool {
        guard let serverError = error as? ServerError else { return true }
        switch serverError {
        case .network, .cancelled, .notAuthenticated: return true
        case let .httpStatus(code, _): return DownloadManager.isTransientStatus(code)
        default: return false
        }
    }

    static func brief(_ error: Error) -> String {
        if let serverError = error as? ServerError {
            switch serverError {
            case .credentialsRejected, .notAuthenticated: return CoreStrings.text("Sign-in expired.")
            case let .network(detail): return detail
            case let .httpStatus(code, _): return CoreStrings.text("Server returned \(code).")
            default: return CoreStrings.text("Download failed.")
            }
        }
        return error.localizedDescription
    }
}
