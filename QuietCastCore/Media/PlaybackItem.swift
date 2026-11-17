import Foundation

/// How to fetch artwork for an item.
///
/// Deliberately not a plain `URL`. Subsonic wants a size parameter and its own
/// auth on the request; Audiobookshelf serves cover art from a different path
/// shape; downloaded items may have a cached file. Keeping it a reference lets
/// the artwork layer resolve at the right size instead of over-fetching.
public enum ArtworkRef: Hashable, Codable, Sendable {
    case none
    case remote(MediaID)
    case url(URL)
    case local(URL)

    // The same keys the compiler would synthesise, so every file already
    // written decodes unchanged. Written out only for `.local`: see
    // `rehomed(_:)`.
    private enum CodingKeys: String, CodingKey { case none, remote, url, local }
    private enum ValueKeys: String, CodingKey { case value = "_0" }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = container.allKeys.first, container.allKeys.count == 1 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Expected exactly one artwork case")
            )
        }
        switch key {
        case .none:
            self = .none
        case .remote:
            let value = try container.nestedContainer(keyedBy: ValueKeys.self, forKey: .remote)
            self = .remote(try value.decode(MediaID.self, forKey: .value))
        case .url:
            let value = try container.nestedContainer(keyedBy: ValueKeys.self, forKey: .url)
            self = .url(try value.decode(URL.self, forKey: .value))
        case .local:
            let value = try container.nestedContainer(keyedBy: ValueKeys.self, forKey: .local)
            self = .local(Self.rehomed(try value.decode(URL.self, forKey: .value)))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            _ = container.nestedContainer(keyedBy: ValueKeys.self, forKey: .none)
        case let .remote(id):
            var value = container.nestedContainer(keyedBy: ValueKeys.self, forKey: .remote)
            try value.encode(id, forKey: .value)
        case let .url(url):
            // Redacted on the way to disk, whoever is writing: a saved queue
            // took the signed cover URL of anything played from the Downloads
            // tab, and `last-played.json` is backed up (§3.73). Nothing needs
            // the credential back: a cover is signed when it is fetched.
            var value = container.nestedContainer(keyedBy: ValueKeys.self, forKey: .url)
            try value.encode(CredentialRedaction.redacting(url), forKey: .value)
        case let .local(url):
            var value = container.nestedContainer(keyedBy: ValueKeys.self, forKey: .local)
            try value.encode(url, forKey: .value)
        }
    }

    /// Whether this reference holds a credential: a `.url` an older build
    /// signed. Read by the stores that clean their files of one.
    public var carriesCredentials: Bool {
        if case let .url(url) = self { return CredentialRedaction.carriesCredentials(url) }
        return false
    }

    /// The same reference with no credential in it.
    public var redacted: ArtworkRef {
        if case let .url(url) = self { return .url(CredentialRedaction.redacting(url)) }
        return self
    }

    /// A file URL saved by an earlier install, moved into this one's container.
    ///
    /// A file URL is absolute, so it names the app's container, and installing
    /// a build can give the app a new one: every run from Xcode does, and on a
    /// phone an update or a restore can. Anything that saved a `.local` cover
    /// (a saved queue started from the Downloads tab) then pointed at a folder
    /// that no longer existed, and Home drew a letter tile where the cover
    /// was. `DownloadManifest` avoids this by storing only a file name; this
    /// repairs every other place on the way back in, including files already
    /// written.
    static func rehomed(_ url: URL, home: URL = URL.homeDirectory) -> URL {
        guard url.isFileURL else { return url }
        let saved = url.standardizedFileURL.pathComponents
        let current = home.standardizedFileURL.pathComponents
        guard let savedMarker = saved.lastIndex(of: "Application"),
              let currentMarker = current.lastIndex(of: "Application"),
              savedMarker + 1 < saved.count,
              currentMarker + 1 < current.count,
              UUID(uuidString: saved[savedMarker + 1]) != nil,
              saved[savedMarker + 1] != current[currentMarker + 1]
        else { return url }
        let tail = saved[(savedMarker + 2)...]
        return tail.reduce(home) { $0.appending(path: $1) }
    }
}

/// A named position within an item, in *item time*.
///
/// Audiobookshelf supplies these for books. Music has none. Podcasts may have
/// them if the publisher provided them.
public struct Chapter: Hashable, Codable, Sendable, Identifiable {
    public let id: Int
    public let title: String
    public let start: TimeInterval
    public let end: TimeInterval

    public var duration: TimeInterval { max(0, end - start) }

    public init(id: Int, title: String, start: TimeInterval, end: TimeInterval) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
    }

    public func contains(_ itemTime: TimeInterval) -> Bool {
        itemTime >= start && itemTime < end
    }
}

public extension Array where Element == Chapter {
    /// Whether these marks plausibly cover an item `duration` seconds long.
    ///
    /// The §3.90 signature is a chapter list authored against a different
    /// edition than the audio: the last mark ends well short of (or past) the
    /// real duration, and every mark drifts from the audio by a growing amount.
    /// "No chapters" is not this check's business, so it answers `true`; a book
    /// with a short, unmarked outro or a few seconds of rounding is normal, so
    /// the tolerance is the larger of 60 seconds and 2% of the duration. Below
    /// that, the marks are taken to describe this audio; above it, they do not,
    /// and something that can fetch a fresh list should.
    func span(_ duration: TimeInterval) -> Bool {
        guard let last, duration > 0 else { return true }
        return abs(duration - last.end) <= Swift.max(60, duration * 0.02)
    }
}

/// Where a scrubber starts and ends within an item. See
/// `PlaybackItem.scrubWindow(at:duration:)`.
public struct ScrubWindow: Hashable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    /// The chapter it is, or nil for the whole item.
    public let chapter: Chapter?

    public var length: TimeInterval { max(end - start, 0) }

    /// How far into the window `itemTime` is, held inside it.
    public func elapsed(at itemTime: TimeInterval) -> TimeInterval {
        min(max(itemTime - start, 0), length)
    }

    /// The item time for a position within the window, as a scrubber reports it.
    public func itemTime(at position: TimeInterval) -> TimeInterval {
        start + min(max(position, 0), length)
    }
}

// `PlaybackSpeed` is the existing enum in `PodcastModels.swift` — a fixed set of
// rates rather than a free `Double`, which is the right constraint. Reused here
// rather than redefined, so the speed picker and this model cannot drift apart.

/// Everything the playback engine needs to play one thing, from any server.
///
/// This is where the three domains converge. Above it, one player; below it,
/// three adapters that each know how to build one of these.
public struct PlaybackItem: Hashable, Codable, Sendable, Identifiable {
    public let id: MediaID
    public let title: String
    /// Artist, author, or podcast name, depending on `id.kind`.
    public let subtitle: String?
    /// `var` so a caller can fill this in without rebuilding the value field by
    /// field — the copy-by-hand mistake that has already silently dropped
    /// fields elsewhere in this codebase. See `PlaybackController.filling(_:)`.
    public var artwork: ArtworkRef
    /// What the server claimed, which may disagree with the timeline — see
    /// `resolvedDuration`.
    public let duration: TimeInterval?
    /// `var` for the same reason `artwork` is: `DownloadManager.localise`
    /// swaps remote parts for local files and used to rebuild this whole value
    /// field by field to do it, which is the copy-by-hand mistake that has
    /// already dropped fields elsewhere. It mutates one property now.
    public var timeline: Timeline
    /// `var` for the same reason `artwork` is, and with a sharper edge: a
    /// download pinned before chapters were captured has none, and
    /// `PlaybackController.enrichChapters` fetches them from the server
    /// *behind* playback that has already started from disk. See
    /// `PlaybackController.adoptChapters(_:)`.
    public var chapters: [Chapter]
    /// Per-item speed override. `nil` means use the user's per-kind default.
    public let defaultSpeed: PlaybackSpeed?
    /// What the source file is, for the line under the title on the player.
    ///
    /// Describes the file **on the server**, not the bytes `AVPlayer` received.
    /// Those are the same thing as long as playback asks for `.original`, which
    /// it does — but a server-side transcoding profile is invisible from here,
    /// so this is a claim about the library rather than about the connection.
    public let quality: AudioQuality?
    /// The album a track comes from, when the server said. Music only; see
    /// `MediaEntry.album`. A `var`, set after construction, for the reason
    /// `artwork` is one.
    public var album: String?
    /// When a podcast episode came out, when the server said. Set after
    /// construction like `album`, and captured onto a download so its row can
    /// say it (forensic audit V7). Never a formatted string: a relative date is
    /// only true when drawn (§3.57).
    public var publishedAt: Date?
    /// The remote id of whoever made this, when the server said so here and
    /// nowhere earlier: Audiobookshelf names a book's authors by id in the
    /// play session and not in its library listing, so a book's queue entry
    /// has none. What lets the player offer "Go to author" for those books
    /// (`PlayerLinks`). Set after construction like `album`; `nil` is "not
    /// known".
    public var makerID: String?
    /// How long the whole item runs, when `timeline` holds only some of it:
    /// a download with files missing, played with no server to stream the
    /// rest (`DownloadManager.offlineItem`). `nil` for an item that is all
    /// there, which is every other one.
    ///
    /// Without it the item's length was the end of its last downloaded file,
    /// so reaching that point read as reaching the end of the book: marked
    /// finished, and pushed to the server as finished (§3.91).
    public var wholeDuration: TimeInterval?
    /// How loud the server says this track is, for volume levelling (1.3 F8).
    /// Music only. Set after construction like `album`, and captured onto a
    /// download, or a downloaded track would be the one that is not levelled.
    public var replayGain: ReplayGain?

    /// Whether some of this item's audio is not in `timeline`.
    public var isMissingAudio: Bool { wholeDuration != nil }

    public init(
        id: MediaID,
        title: String,
        subtitle: String? = nil,
        artwork: ArtworkRef = .none,
        duration: TimeInterval? = nil,
        timeline: Timeline,
        chapters: [Chapter] = [],
        defaultSpeed: PlaybackSpeed? = nil,
        quality: AudioQuality? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.artwork = artwork
        self.duration = duration
        self.timeline = timeline
        self.chapters = chapters
        self.defaultSpeed = defaultSpeed
        self.quality = quality
    }

    public var kind: MediaKind { id.kind }

    /// Prefer the timeline's own total over the server's claim.
    ///
    /// The timeline is built from the files that will actually be played, so it
    /// is what the scrubber must agree with. Servers report book durations that
    /// disagree with the sum of their parts often enough to matter.
    public var resolvedDuration: TimeInterval {
        guard !timeline.isEmpty else { return duration ?? 0 }
        return max(timeline.duration, wholeDuration ?? 0)
    }

    public func chapter(at itemTime: TimeInterval) -> Chapter? {
        chapters.first { $0.contains(itemTime) }
    }

    /// The stretch of the item a scrubber spans: the chapter playing, or the
    /// whole item when there is none.
    ///
    /// **One answer for every screen.** The player's scrubber spanned the
    /// chapter while the lock screen, CarPlay and the Watch were handed the
    /// whole book, so the phone read 22:46 of a 33-minute chapter and the car,
    /// beside it, 4:39:37 of twelve hours (2026-10-04). Both were right about
    /// different things, which to a listener is one of them being wrong.
    public func scrubWindow(at itemTime: TimeInterval, duration: TimeInterval) -> ScrubWindow {
        if let chapter = chapter(at: itemTime), chapter.duration > 0 {
            return ScrubWindow(start: chapter.start, end: chapter.end, chapter: chapter)
        }
        return ScrubWindow(start: 0, end: max(duration, 0), chapter: nil)
    }

    public func chapter(after itemTime: TimeInterval) -> Chapter? {
        chapters.first { $0.start > itemTime }
    }

    /// The chapter to jump to on "previous chapter".
    ///
    /// Within the first few seconds of a chapter this returns the one before,
    /// matching how every audiobook player behaves — otherwise the button
    /// appears to do nothing.
    public func chapter(before itemTime: TimeInterval, restartThreshold: TimeInterval = 3) -> Chapter? {
        guard let current = chapter(at: itemTime) else {
            return chapters.last { $0.start < itemTime }
        }
        if itemTime - current.start > restartThreshold {
            return current
        }
        return chapters.last { $0.end <= current.start }
    }
}

extension PlaybackItem {
    /// This item as the single queue entry that describes it.
    ///
    /// `PlaybackController.play(_:as:)` needs the queue to describe what is
    /// playing — `snapshot` refuses to answer while the two disagree, and
    /// `handlePartEnded` reads `queue.peekNext` to decide what follows. A
    /// caller that has the real `MediaEntry` should pass it; this is the
    /// fallback for the ones that never had one, which is every screen that
    /// starts playback from a `DownloadManifest`.
    ///
    /// A `PlaybackItem` is always one playable leaf — a track, a whole book, or
    /// one episode — so `offlineRole` is total here for the same reason it is
    /// total for a download.
    ///
    /// **What it cannot carry is `nil`, not a claim.** `ordinal`, `childCount`,
    /// `parentID` and `publishedAt` are not on a `PlaybackItem` at all, and
    /// `nil` is this codebase's word for "not known" throughout. `isFavourite`
    /// is the one field where the default is a claim rather than an absence —
    /// so the star on a book played this way reads unfilled until something
    /// with the real entry replaces it, which is the reason to pass one.
    public var asMediaEntry: MediaEntry {
        MediaEntry(
            id: id,
            role: id.kind.offlineRole,
            title: title,
            subtitle: subtitle,
            artwork: artwork,
            duration: resolvedDuration,
            quality: quality
        )
    }
}
