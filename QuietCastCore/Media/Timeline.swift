import Foundation

/// Where the bytes for one part come from.
public enum SourceRef: Hashable, Codable, Sendable {
    /// Fetch from the server. The URL already carries whatever auth the server
    /// wants in the query string — see the note on `MediaServer.streamRequest`.
    case remote(URL)
    /// A file already on disk.
    case local(URL)

    public var url: URL {
        switch self {
        case let .remote(url), let .local(url): url
        }
    }

    public var isLocal: Bool {
        if case .local = self { return true }
        return false
    }
}

/// One or more physical files presented as a single continuous position space.
///
/// This is the abstraction the whole app rests on. A music track and a podcast
/// episode are the **one-part degenerate case**; an audiobook is the general
/// case, where a single book is fifteen `.m4a` files but the user's position is
/// always book-relative.
///
/// Everything above this type — the scrubber, resume positions, chapters, sleep
/// timers, Now Playing, CarPlay — works in *item time* and never learns that
/// files exist. Everything below translates to `(part, offsetInPart)`. Routing
/// even single-file music through it is what stops audiobook support becoming a
/// bolt-on later.
///
/// Audiobookshelf's play-session response hands each audio track a `startOffset`
/// that maps onto `Part.startOffset` directly.
public struct Timeline: Hashable, Codable, Sendable {

    public struct Part: Hashable, Codable, Sendable, Identifiable {
        /// Position in `parts`, and the value the playback engine uses to ask a
        /// server for the right file.
        public let index: Int
        /// Where this part begins within the item.
        public let startOffset: TimeInterval
        public let duration: TimeInterval
        public let source: SourceRef

        /// Where to play from if `source` will not open.
        ///
        /// Set by `replacingSource`, which is how a completed download takes
        /// over from a stream — so it holds the remote URL the file was
        /// downloaded from, auth and all. A downloaded file is not guaranteed
        /// playable: the stream was transcoded to something the device asked
        /// for and the download is whatever the server had, so a library full
        /// of FLAC produces files that open on one device and not another.
        /// Without this the item simply stopped, and the audio it could have
        /// played was one request away.
        public let fallback: SourceRef?

        public var id: Int { index }

        /// Item time just past the last frame of this part.
        public var endOffset: TimeInterval { startOffset + duration }

        public init(
            index: Int,
            startOffset: TimeInterval,
            duration: TimeInterval,
            source: SourceRef,
            fallback: SourceRef? = nil
        ) {
            self.index = index
            self.startOffset = startOffset
            self.duration = duration
            self.source = source
            self.fallback = fallback
        }
    }

    public let parts: [Part]

    /// Total playable length of the item.
    public var duration: TimeInterval { parts.last?.endOffset ?? 0 }

    public var isEmpty: Bool { parts.isEmpty }

    /// True for music and podcasts — lets callers skip work that only multi-file
    /// items need.
    public var isSinglePart: Bool { parts.count == 1 }

    /// Builds a timeline from parts that already know their offsets.
    ///
    /// Parts are sorted by `startOffset` defensively: server responses are not
    /// guaranteed ordered, and an out-of-order part would break the binary
    /// search in `locate`.
    public init(parts: [Part]) {
        self.parts = parts.sorted { $0.startOffset < $1.startOffset }
    }

    /// Builds a timeline by laying durations end to end.
    ///
    /// This is the common case: a server gives us an ordered list of files and
    /// their lengths, and offsets are implied by the order.
    public init(sequentialDurations: [(duration: TimeInterval, source: SourceRef)]) {
        var parts: [Part] = []
        var cursor: TimeInterval = 0
        for (index, entry) in sequentialDurations.enumerated() {
            parts.append(
                Part(index: index, startOffset: cursor, duration: entry.duration, source: entry.source)
            )
            cursor += entry.duration
        }
        self.parts = parts
    }

    /// The single-part case, spelled out so callers do not have to think about
    /// offsets for music.
    public static func single(duration: TimeInterval, source: SourceRef) -> Timeline {
        Timeline(parts: [Part(index: 0, startOffset: 0, duration: duration, source: source)])
    }

    // MARK: - Translation

    /// Item time → the part playing at that moment, and how far into it.
    ///
    /// Returns `nil` only for an empty timeline. Out-of-range input is clamped
    /// rather than rejected: a scrubber drag or a stale resume position from
    /// another device can legitimately land outside, and clamping is what the
    /// user means in both cases.
    ///
    /// A time exactly on a boundary belongs to the *later* part — parts cover
    /// `[startOffset, endOffset)` — except at the very end of the item, where it
    /// clamps to the final frame of the last part so seeking to the end does not
    /// fall off it.
    public func locate(_ itemTime: TimeInterval) -> (part: Part, offsetInPart: TimeInterval)? {
        guard !parts.isEmpty else { return nil }

        if itemTime <= 0, let first = parts.first {
            return (first, 0)
        }
        if itemTime >= duration, let last = parts.last {
            return (last, last.duration)
        }

        // Binary search for the last part starting at or before itemTime.
        var low = 0
        var high = parts.count - 1
        var found = 0
        while low <= high {
            let mid = (low + high) / 2
            if parts[mid].startOffset <= itemTime {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        // Zero-length parts can share a startOffset with the part that follows.
        // Walk forward off them so we never hand back a part with nothing in it.
        var index = found
        while index < parts.count - 1, parts[index].duration <= 0 {
            index += 1
        }

        let part = parts[index]
        let offset = min(max(0, itemTime - part.startOffset), part.duration)
        return (part, offset)
    }

    /// `(part, offsetInPart)` → item time. The inverse of `locate`.
    ///
    /// The offset is clamped **within the part** before being converted, not
    /// afterwards. Clamping only the result would let a negative offset report a
    /// time that belongs to the previous part — the position would look
    /// plausible and be silently wrong, which is worse than being obviously off.
    public func itemTime(part: Part, offsetInPart: TimeInterval) -> TimeInterval {
        let bounded = min(max(0, offsetInPart), part.duration)
        return min(max(0, part.startOffset + bounded), duration)
    }

    /// Convenience for the playback engine, which knows the part index it loaded
    /// into the player but not the part itself.
    public func itemTime(partIndex: Int, offsetInPart: TimeInterval) -> TimeInterval? {
        guard let part = part(at: partIndex) else { return nil }
        return itemTime(part: part, offsetInPart: offsetInPart)
    }

    public func part(at index: Int) -> Part? {
        parts.first { $0.index == index }
    }

    /// The part after the given one, for pre-loading into `AVQueuePlayer`.
    public func part(after index: Int) -> Part? {
        guard let position = parts.firstIndex(where: { $0.index == index }) else { return nil }
        let next = parts.index(after: position)
        return next < parts.endIndex ? parts[next] : nil
    }

    /// Whether every part is on disk — i.e. the item is fully playable offline.
    ///
    /// Deliberately all-or-nothing. A book with 12 of 15 parts downloaded is not
    /// playable offline past part 12, and the UI must say so rather than let the
    /// user discover it in a tunnel.
    public var isFullyLocal: Bool {
        !parts.isEmpty && parts.allSatisfy(\.source.isLocal)
    }

    /// Item time at which offline playback would stop, if it would.
    ///
    /// `nil` when the whole item is available locally.
    public var localPlaybackLimit: TimeInterval? {
        guard !isFullyLocal else { return nil }
        guard let firstRemote = parts.first(where: { !$0.source.isLocal }) else { return nil }
        return firstRemote.startOffset
    }

    /// Swaps a part's source, for when a download completes mid-session.
    ///
    /// The source being replaced is kept as the part's `fallback`, so playback
    /// can go back to it if the new one turns out not to open. Swapping a part
    /// onto its own fallback clears the fallback rather than pointing it at the
    /// source that just failed — otherwise recovery would ping-pong.
    public func replacingSource(atIndex index: Int, with source: SourceRef) -> Timeline {
        Timeline(parts: parts.map { part in
            guard part.index == index, part.source != source else { return part }
            return Part(
                index: part.index,
                startOffset: part.startOffset,
                duration: part.duration,
                source: source,
                fallback: part.fallback == source ? nil : part.source
            )
        })
    }

    /// How far apart two parts' edges may be and still count as touching.
    /// Servers round each file's length, so offsets drift by fractions of a
    /// second; a missing file is minutes.
    static let seamTolerance: TimeInterval = 1

    /// The part after `index` when it begins where that one ends, for
    /// pre-loading: a timeline built from a download with a file missing has a
    /// hole there, and rolling gaplessly across it would skip the listener
    /// past audio they never heard (§3.91).
    public func contiguousPart(after index: Int) -> Part? {
        guard let current = part(at: index), let next = part(after: index) else { return nil }
        return next.startOffset - current.endOffset <= Self.seamTolerance ? next : nil
    }

    /// Whether `itemTime` falls inside a part this timeline actually has.
    /// False inside a hole, and past the last part's end.
    public func covers(_ itemTime: TimeInterval) -> Bool {
        parts.contains { itemTime >= $0.startOffset - Self.seamTolerance && itemTime < $0.endOffset }
    }

    /// Moves a part onto its fallback source, for when the current one will not
    /// play. Returns `nil` when there is nothing to fall back to.
    /// The same timeline with every stream's address passed through `move`,
    /// which answers `nil` for one that stays where it is. Files on disk are
    /// not touched; the stream a downloaded part falls back to is.
    ///
    /// For a server that has moved between its addresses (`ServerRoute`):
    /// what is playing was resolved at the one it has just left.
    ///
    /// - Parameter kept: a part left exactly as it is, for a stream that is
    ///   playing and has no need to be loaded again.
    public func rebased(keepingPart kept: Int? = nil, _ move: (URL) -> URL?) -> Timeline {
        func moved(_ source: SourceRef?) -> SourceRef? {
            guard case let .remote(url)? = source, let new = move(url) else { return source }
            return .remote(new)
        }
        return Timeline(parts: parts.map { part in
            guard part.index != kept else { return part }
            return Part(
                index: part.index,
                startOffset: part.startOffset,
                duration: part.duration,
                source: moved(part.source) ?? part.source,
                fallback: moved(part.fallback)
            )
        })
    }

    public func fallingBack(atIndex index: Int) -> Timeline? {
        guard let part = part(at: index), let fallback = part.fallback else { return nil }
        return replacingSource(atIndex: index, with: fallback)
    }
}
