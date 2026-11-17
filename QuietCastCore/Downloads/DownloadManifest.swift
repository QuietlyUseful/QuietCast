import Foundation

/// One file of a download.
///
/// An audiobook has as many of these as it has audio files; music and podcasts
/// have exactly one. Parts are tracked individually because a book can be
/// twelve-fifteenths downloaded, and pretending otherwise is what makes an
/// offline player run out of audio in a tunnel.
public struct DownloadPart: Hashable, Codable, Sendable, Identifiable {
    public enum State: Hashable, Codable, Sendable {
        case pending
        case downloading(fractionCompleted: Double)
        case completed
        case failed(reason: String)

        public var isCompleted: Bool {
            if case .completed = self { return true }
            return false
        }

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    /// Matches `Timeline.Part.index`, so a completed part can be swapped into a
    /// timeline without a lookup table.
    public let index: Int
    public let startOffset: TimeInterval
    public let duration: TimeInterval
    /// Filename within the item's download directory.
    ///
    /// Its extension is set once the response reveals the real container type.
    /// AVFoundation infers format from the extension, so a placeholder like
    /// `.audio` produces a file that downloads perfectly and will not play.
    public var fileName: String
    public var state: State
    public var expectedBytes: Int64?
    public var downloadedBytes: Int64
    /// How many times starting this part has been attempted.
    ///
    /// Persisted rather than kept in memory so the count survives a relaunch —
    /// otherwise a part that fails to start once per launch retries for ever and
    /// never reaches the limit that is supposed to stop it.
    public var attemptCount: Int
    /// Whether a failure was the connection's rather than the server's
    /// answer, so the part is worth fetching again unasked the next time
    /// the app has a server (`DownloadManager.reviveInterruptedParts`).
    /// False for anything else, and for every part saved before it existed.
    public var retriesLater: Bool = false

    public var id: Int { index }

    public init(
        index: Int,
        startOffset: TimeInterval,
        duration: TimeInterval,
        fileName: String,
        state: State = .pending,
        expectedBytes: Int64? = nil,
        downloadedBytes: Int64 = 0,
        attemptCount: Int = 0
    ) {
        self.index = index
        self.startOffset = startOffset
        self.duration = duration
        self.fileName = fileName
        self.state = state
        self.expectedBytes = expectedBytes
        self.downloadedBytes = downloadedBytes
        self.attemptCount = attemptCount
    }

    /// Spelled out because the synthesised one would reject every manifest
    /// already on disk.
    ///
    /// A default value does not make a `Codable` property optional at decode
    /// time: a missing key throws, and one throw here fails the whole snapshot
    /// and loses every manifest — which orphans the audio they point at. Any
    /// field added to this type from now on must be decoded the same way.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        startOffset = try container.decode(TimeInterval.self, forKey: .startOffset)
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        fileName = try container.decode(String.self, forKey: .fileName)
        state = try container.decode(State.self, forKey: .state)
        expectedBytes = try container.decodeIfPresent(Int64.self, forKey: .expectedBytes)
        downloadedBytes = try container.decode(Int64.self, forKey: .downloadedBytes)
        attemptCount = try container.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
        retriesLater = try container.decodeIfPresent(Bool.self, forKey: .retriesLater) ?? false
    }
}

/// Everything needed to fetch, track and play one item offline.
public struct DownloadManifest: Hashable, Codable, Sendable, Identifiable {
    public enum State: Hashable, Codable, Sendable {
        case queued
        case downloading(fractionCompleted: Double)
        /// Every part is on disk.
        case completed
        /// Some parts are on disk and some failed. The item plays up to the
        /// first missing part and no further.
        case partial(completedParts: Int, totalParts: Int)
        case failed(reason: String)

        public var isPlayableOffline: Bool {
            if case .completed = self { return true }
            return false
        }
    }

    /// **`var`, and only one thing may write it.**
    ///
    /// A `MediaID` carries the server's local `UUID`, which used to be minted
    /// afresh on every sign-in — so a listener who signed in again kept the
    /// audio and lost the name it was filed under, and every downloaded track
    /// streamed. `ServerStore` no longer does that, and
    /// `DownloadStore.adoptOrphanedServerIdentities` is the one place allowed
    /// to re-file a manifest that was orphaned before it stopped. It renames
    /// the folder in the same operation; assigning this anywhere else would
    /// point a manifest at audio that is not there.
    public var id: MediaID
    /// Not `let`. A retry or a re-download reuses whatever manifest is
    /// already on disk for this id (see `DownloadManager.download`), and a
    /// manifest saved before a metadata fix — or from a path that resolved
    /// an episode's title incorrectly — must be able to pick up a corrected
    /// title the next time it is downloaded, not carry the wrong one
    /// forever because the only value ever written was the first one.
    public var title: String
    public var subtitle: String?
    /// The track's album, when the server said. Absent from every manifest
    /// written before it was captured; the mini player then falls back to
    /// the artist line.
    public var album: String?
    /// When a podcast episode came out, captured from the item. Absent from
    /// every manifest written before it was captured, until
    /// `DownloadManager.repairPodcastMetadata` fills it in.
    public var publishedAt: Date?
    /// How loud the server says a track is, captured for volume levelling
    /// (1.3 F8). Absent from every manifest written before it was captured:
    /// that track plays as it always did until it is downloaded again.
    public var replayGain: ReplayGain?
    public var parts: [DownloadPart]
    public var quality: StreamQuality
    public var pinnedAt: Date
    /// Set when the whole item finished, for eviction ordering.
    public var completedAt: Date?
    /// Cover art, captured when the download was queued. **Unsigned**: it is
    /// signed when it is fetched (`PinnedURLSession.data(from:)`), and written
    /// to disk redacted whatever it holds. Every one of these used to carry
    /// the server's credential, 77 of 77 on one simulator (§3.73).
    public var artworkURL: URL?
    /// Protected from eviction. The listener said to keep this one.
    public var isKept: Bool
    /// The remote id of the playlist or album a music track was downloaded
    /// as part of, when it was downloaded from one. `nil` for anything
    /// downloaded on its own (a search result, a single track), and always
    /// `nil` for a podcast or audiobook — a podcast already groups by its
    /// show's own id, and an audiobook never groups at all.
    ///
    /// A track has no album or artist id of its own to group by once it is
    /// on disk, and its `subtitle` is the credited performers rather than a
    /// stable identity — a cast recording credits a different combination on
    /// nearly every track, so grouping by that string alone left an album's
    /// downloads scattered across near-singleton groups instead of one row.
    /// This is captured once, from the collection screen a download was
    /// started from, so every track downloaded through it agrees.
    public var groupID: String?
    /// The playlist or album's own name, captured alongside `groupID` — the
    /// group's display title should be *that* name, not any one track's own
    /// subtitle.
    public var groupTitle: String?
    /// This track's position within the album or playlist it was downloaded
    /// from, captured at the same moment as `groupID`.
    ///
    /// Downloads for a whole album are queued in the right order but do not
    /// *finish* in it — files differ in size and transfers run concurrently,
    /// so `completedAt` scrambles a 36-track album into whatever order the
    /// network happened to finish them in. Sorting a group by this instead of
    /// by completion time is what keeps an offline track list in the order
    /// the album is actually meant to play, and — together with `groupID` —
    /// is what lets `CollectionDetailView` show real track numbers with no
    /// server reachable at all.
    public var groupIndex: Int?
    /// Whether `groupID` names a playlist rather than an album. Both a
    /// playlist and an album group under `DownloadGroup.Key.album`, but they
    /// browse through different server endpoints — `DownloadGroup
    /// .asCollectionEntry` needs this to reconstruct the right `MediaEntry
    /// .Role` when it points a Downloads-tab tap at the same
    /// `CollectionDetailView` the Library uses, rather than guessing album
    /// and being wrong for a downloaded playlist.
    public var groupIsPlaylist: Bool
    /// What the file on the **server** was, captured when the download was
    /// queued, so a downloaded track can still show its quality badge with
    /// nothing reachable.
    ///
    /// Only meaningful alongside `quality == .original`. Ask for it through
    /// `offlineQuality`, which enforces that: a track fetched as Standard is a
    /// 192 kbps MP3 on this device however good the FLAC upstream is, and
    /// badging the copy by the original would be describing a file that is not
    /// the one about to play.
    public var sourceQuality: AudioQuality?

    /// The item's chapters, captured when the download was queued.
    ///
    /// **Downloading something has to capture everything needed to play it**,
    /// and until now this was the one thing it did not. Chapters come from the
    /// server, so an item rebuilt by `DownloadManager.offlineItem` had none —
    /// which did not show while the tap path always asked the server first and
    /// only fell back to disk on an outright failure. The moment disk is
    /// *preferred*, that gap becomes a downloaded audiobook with its chapter
    /// list missing.
    ///
    /// Empty for music, which has none, and for anything pinned by a build
    /// before this existed — see `PlaybackController.playCurrentQueueEntry`,
    /// which will not take the offline path when that would lose chapters it
    /// could still fetch.
    public var chapters: [Chapter]

    /// The cover **on this device**, as a file name inside the item's own
    /// download folder.
    ///
    /// **A name, never a path.** An app container's directory is renamed on
    /// every update, so an absolute URL written here would be a path to
    /// nothing the first time the app was upgraded — the same reason a part
    /// stores `fileName` rather than a URL.
    ///
    /// `nil` means no cover has been fetched: everything pinned by a build
    /// before this existed, and anything whose server had no cover to give.
    /// `DownloadManager.repairMissingArtwork` fills the first group in.
    public var artworkFileName: String?

    /// Where this item's files actually are. **Stamped by `DownloadStore` as
    /// the manifest is read out, and never encoded.**
    ///
    /// A manifest on its own cannot say where it lives — only the store knows
    /// the root, and the root moves. Rather than hand every screen a store to
    /// ask, the store fills this in on the way out, so `artwork` below can be
    /// a plain computed property that a pure function over `[DownloadManifest]`
    /// (`DownloadGrouping`, `OfflineLibrary`) can use without plumbing.
    ///
    /// Excluded from `encode(to:)` for the reason `artworkFileName` is a name:
    /// persisting it would persist a path that stops being true.
    public var directory: URL?

    /// The cover to draw, preferring the copy on disk.
    ///
    /// **One resolver, deliberately.** Every offline surface — the Downloads
    /// tab, Home's fallback shelves, CarPlay, the lock screen, the player —
    /// used `artworkURL`, the *remote* cover captured at download time, which
    /// is a URL to a server that by definition may not be there. A phone full
    /// of downloads showed grey letter tiles for all of them the moment it
    /// lost signal, and `waitsForConnectivity` meant each of those tiles held
    /// a request open for two minutes rather than failing.
    public var artwork: ArtworkRef {
        if let localArtworkURL { return .local(localArtworkURL) }
        return artworkURL.map(ArtworkRef.url) ?? .none
    }

    /// The cover file, when one has been fetched *and* the store has said
    /// where this download lives.
    public var localArtworkURL: URL? {
        guard let artworkFileName, let directory else { return nil }
        return directory.appending(path: artworkFileName)
    }

    /// The same choice as `artwork`, as a plain URL — which is what
    /// `ArtworkImage` and `QuietArtwork` take.
    public var displayArtworkURL: URL? { localArtworkURL ?? artworkURL }

    public init(
        id: MediaID,
        title: String,
        subtitle: String? = nil,
        parts: [DownloadPart],
        quality: StreamQuality = .original,
        pinnedAt: Date = Date(),
        completedAt: Date? = nil,
        artworkURL: URL? = nil,
        isKept: Bool = false,
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIndex: Int? = nil,
        groupIsPlaylist: Bool = false,
        sourceQuality: AudioQuality? = nil,
        chapters: [Chapter] = [],
        artworkFileName: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.parts = parts
        self.quality = quality
        self.pinnedAt = pinnedAt
        self.completedAt = completedAt
        self.artworkURL = artworkURL
        self.isKept = isKept
        self.groupID = groupID
        self.groupTitle = groupTitle
        self.groupIndex = groupIndex
        self.groupIsPlaylist = groupIsPlaylist
        self.sourceQuality = sourceQuality
        self.chapters = chapters
        self.artworkFileName = artworkFileName
    }

    /// The quality to show for the copy **on this device**, which is only the
    /// server's file when the download was not re-encoded.
    public var offlineQuality: AudioQuality? {
        guard case .original = quality else { return nil }
        return sourceQuality
    }

    /// Spelled out rather than synthesised. Both `Codable` requirements below
    /// are hand-written, and the compiler only derives `CodingKeys` for a
    /// conformance it is deriving something else for — so leaving it implicit
    /// would stop compiling the moment `encode(to:)` was written by hand.
    /// `directory` is deliberately absent: it is not persisted.
    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, parts, quality, pinnedAt, completedAt
        case artworkURL, isKept, groupID, groupTitle, groupIndex, groupIsPlaylist
        case sourceQuality, chapters, artworkFileName, album, publishedAt
        case replayGain
    }

    /// Hand-written for the same reason `DownloadPart`'s is: a `Codable`
    /// property's default value is not used when its key is missing, so adding
    /// one would throw on every manifest already written — and a single throw
    /// loses the whole file, orphaning the audio it describes.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(MediaID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        parts = try container.decode([DownloadPart].self, forKey: .parts)
        quality = try container.decode(StreamQuality.self, forKey: .quality)
        pinnedAt = try container.decode(Date.self, forKey: .pinnedAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        artworkURL = try container.decodeIfPresent(URL.self, forKey: .artworkURL)
        isKept = try container.decodeIfPresent(Bool.self, forKey: .isKept) ?? false
        groupID = try container.decodeIfPresent(String.self, forKey: .groupID)
        groupTitle = try container.decodeIfPresent(String.self, forKey: .groupTitle)
        groupIndex = try container.decodeIfPresent(Int.self, forKey: .groupIndex)
        groupIsPlaylist = try container.decodeIfPresent(Bool.self, forKey: .groupIsPlaylist) ?? false
        sourceQuality = try container.decodeIfPresent(AudioQuality.self, forKey: .sourceQuality)
        // Absent from every manifest written before chapters were captured.
        chapters = try container.decodeIfPresent([Chapter].self, forKey: .chapters) ?? []
        artworkFileName = try container.decodeIfPresent(String.self, forKey: .artworkFileName)
        album = try container.decodeIfPresent(String.self, forKey: .album)
        publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
        replayGain = try container.decodeIfPresent(ReplayGain.self, forKey: .replayGain)
        // Never read back: it is a path, and a path does not survive an app
        // update. `DownloadStore` stamps it on the way out instead.
        directory = nil
    }

    /// Hand-written to leave `directory` out, and to redact `artworkURL`. Every
    /// other field is written exactly as the synthesised encoder would write it.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(subtitle, forKey: .subtitle)
        try container.encode(parts, forKey: .parts)
        try container.encode(quality, forKey: .quality)
        try container.encode(pinnedAt, forKey: .pinnedAt)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        // Redacted whoever set it. See `artworkURL`.
        try container.encodeIfPresent(artworkURL.map(CredentialRedaction.redacting), forKey: .artworkURL)
        try container.encode(isKept, forKey: .isKept)
        try container.encodeIfPresent(groupID, forKey: .groupID)
        try container.encodeIfPresent(groupTitle, forKey: .groupTitle)
        try container.encodeIfPresent(groupIndex, forKey: .groupIndex)
        try container.encode(groupIsPlaylist, forKey: .groupIsPlaylist)
        try container.encodeIfPresent(sourceQuality, forKey: .sourceQuality)
        try container.encode(chapters, forKey: .chapters)
        try container.encodeIfPresent(artworkFileName, forKey: .artworkFileName)
        try container.encodeIfPresent(album, forKey: .album)
        try container.encodeIfPresent(publishedAt, forKey: .publishedAt)
        try container.encodeIfPresent(replayGain, forKey: .replayGain)
    }

    // MARK: - Aggregate state

    public var state: State {
        guard !parts.isEmpty else { return .failed(reason: CoreStrings.text("Nothing to download.")) }

        if parts.allSatisfy(\.state.isCompleted) { return .completed }

        let completed = parts.filter(\.state.isCompleted).count

        // A failure only matters once nothing is still in flight; otherwise the
        // item is still making progress and the retry can happen at the end.
        let stillWorking = parts.contains { part in
            switch part.state {
            case .pending, .downloading: true
            case .completed, .failed: false
            }
        }

        if !stillWorking, parts.contains(where: \.state.isFailed) {
            return completed == 0
                ? .failed(reason: firstFailureReason ?? CoreStrings.text("Download failed."))
                : .partial(completedParts: completed, totalParts: parts.count)
        }

        if parts.allSatisfy({ $0.state == .pending }) { return .queued }
        return .downloading(fractionCompleted: fractionCompleted)
    }

    private var firstFailureReason: String? {
        for part in parts {
            if case let .failed(reason) = part.state { return reason }
        }
        return nil
    }

    /// Weighted by bytes where they are known, and by part count where they are
    /// not — a book whose parts differ wildly in length would otherwise show a
    /// progress bar that jumps.
    public var fractionCompleted: Double {
        guard !parts.isEmpty else { return 0 }

        let expected = parts.compactMap(\.expectedBytes).saturatingTotal
        if expected > 0, parts.allSatisfy({ $0.expectedBytes != nil }) {
            let done = parts.reduce(Int64(0)) { $0 + $1.downloadedBytes }
            return min(1, Double(done) / Double(expected))
        }

        let perPart = parts.reduce(0.0) { total, part in
            switch part.state {
            case .completed: total + 1
            case let .downloading(fraction): total + fraction
            case .pending, .failed: total
            }
        }
        return perPart / Double(parts.count)
    }

    public var downloadedBytes: Int64 {
        parts.reduce(0) { $0 + $1.downloadedBytes }
    }

    /// Whether any of this is on the device to play: every finished part
    /// plays with no server (`DownloadManager.offlineItem`), whatever became
    /// of the rest.
    ///
    /// What a screen asks before listing or offering a download with no
    /// server to fall back to. `state.isPlayableOffline`, which is "all of
    /// it", was asked instead in six places, so a book missing one file was
    /// left out of the offline Library, Home and Search, the car's
    /// Downloads and Siri, and could not be played from its own row (§3.91).
    public var hasAudioOnDevice: Bool {
        parts.contains { $0.state.isCompleted }
    }

    /// Whether the finished parts run from the start with no gap before the
    /// first missing one: "plays offline to …" is then the whole truth.
    public var missingPartsAreAtTheEnd: Bool {
        let ordered = parts.sorted { $0.index < $1.index }
        guard let firstMissing = ordered.firstIndex(where: { !$0.state.isCompleted }) else { return true }
        return ordered[firstMissing...].allSatisfy { !$0.state.isCompleted }
    }

    /// How long the audio this describes runs, summed over its parts.
    ///
    /// The only duration a download has once no server can be asked, and what a
    /// row built from a manifest alone shows. `nil` rather than `0` when the
    /// parts never carried one: "0m" reads as an item with nothing in it, and
    /// the callers all treat an absent duration as "don't say".
    public var offlineDuration: TimeInterval? {
        let total = parts.reduce(0) { $0 + $1.duration }
        return total > 0 ? total : nil
    }

    /// How far into the item offline playback can reach.
    ///
    /// `nil` when the whole thing is available. This is the number the UI must
    /// show for a partial book: "playable to 4h 12m" is honest, "downloading"
    /// is not.
    public var offlineLimit: TimeInterval? {
        guard !parts.allSatisfy(\.state.isCompleted) else { return nil }
        // Parts are contiguous, so the limit is where the first missing one
        // begins — later completed parts are unreachable without it.
        guard let firstMissing = parts.sorted(by: { $0.index < $1.index })
            .first(where: { !$0.state.isCompleted })
        else { return nil }
        return firstMissing.startOffset
    }

    // MARK: - Building

    /// Derives a manifest from an item's timeline.
    ///
    /// File names are taken from the part index rather than the remote URL,
    /// because a stream URL carries auth in its query string and is not a stable
    /// identity for anything.
    public static func make(
        for item: PlaybackItem,
        quality: StreamQuality = .original,
        now: Date = Date(),
        groupID: String? = nil,
        groupTitle: String? = nil,
        groupIndex: Int? = nil,
        groupIsPlaylist: Bool = false
    ) -> DownloadManifest {
        var manifest = DownloadManifest(
            id: item.id,
            title: item.title,
            subtitle: item.subtitle,
            parts: item.timeline.parts.map { part in
                DownloadPart(
                    index: part.index,
                    startOffset: part.startOffset,
                    duration: part.duration,
                    fileName: "part-\(part.index)\(Self.placeholderExtension)"
                )
            },
            quality: quality,
            pinnedAt: now,
            groupID: groupID,
            groupTitle: groupTitle,
            groupIndex: groupIndex,
            groupIsPlaylist: groupIsPlaylist,
            sourceQuality: item.quality,
            chapters: item.chapters
        )
        manifest.album = item.album
        manifest.replayGain = item.replayGain
        return manifest
    }

    /// Marks a file whose type is not yet known. Anything still carrying this
    /// cannot be played and must be fetched again.
    public static let placeholderExtension = ".pending"

    /// Whether this download's files are still the item's files: the same
    /// number of them, each as long and starting where it did.
    ///
    /// A part is fetched, and swapped into a timeline, **by its index**. When
    /// the book's files change on the server (a rescan, duplicates removed,
    /// an edition replaced) the indexes name different audio, and nothing
    /// noticed: a retried part was the server's new file filed at the old
    /// offset, and a downloaded file was played in a slot it no longer
    /// belonged to (§3.91).
    public func matches(_ timeline: Timeline) -> Bool {
        guard parts.count == timeline.parts.count else { return false }
        return parts.allSatisfy { part in
            guard let other = timeline.part(at: part.index) else { return false }
            return abs(other.duration - part.duration) <= Self.shapeTolerance
                && abs(other.startOffset - part.startOffset) <= Self.shapeTolerance
        }
    }

    /// Servers round a file's length differently from one answer to the
    /// next; a different file is out by far more.
    static let shapeTolerance: TimeInterval = 2

    /// Rewrites a timeline to play from disk wherever a part has completed.
    ///
    /// Parts that have not finished keep their remote source, so a partly
    /// downloaded book still streams the rest when there is a connection — and
    /// stops honestly at `offlineLimit` when there is not.
    public func localisedTimeline(_ timeline: Timeline, directory: URL) -> Timeline {
        var result = timeline
        for part in parts where part.state.isCompleted {
            result = result.replacingSource(
                atIndex: part.index,
                with: .local(directory.appending(path: part.fileName))
            )
        }
        return result
    }
}
