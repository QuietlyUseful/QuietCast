import Foundation

/// Tracks where playback is, in item time, across a multi-part `Timeline`.
///
/// The playback engine knows only which part it loaded into the player and how
/// far into that part the player has reached. Everything the user sees — the
/// scrubber, chapters, resume positions, sleep timers, Now Playing — is in item
/// time. This is the only place that translates between the two.
///
/// Kept separate from the engine, and free of AVFoundation, so the arithmetic
/// that audiobooks depend on can be tested without a player.
public struct TimelineCursor: Equatable, Sendable {
    public private(set) var timeline: Timeline
    /// Index of the part currently loaded in the player.
    public private(set) var partIndex: Int
    /// How far into that part the player has reached.
    public private(set) var offsetInPart: TimeInterval

    public init(timeline: Timeline, partIndex: Int = 0, offsetInPart: TimeInterval = 0) {
        self.timeline = timeline
        self.partIndex = partIndex
        self.offsetInPart = offsetInPart
    }

    /// Position within the whole item.
    public var itemTime: TimeInterval {
        timeline.itemTime(partIndex: partIndex, offsetInPart: offsetInPart) ?? 0
    }

    public var duration: TimeInterval { timeline.duration }

    public var currentPart: Timeline.Part? { timeline.part(at: partIndex) }

    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, itemTime / duration))
    }

    /// True when the player has reached the end of the part it is playing and
    /// another part follows — the moment the engine must load the next file.
    public func needsAdvance(atPartEnd tolerance: TimeInterval = 0.35) -> Bool {
        guard let part = currentPart, timeline.part(after: partIndex) != nil else { return false }
        return offsetInPart >= part.duration - tolerance
    }

    // MARK: - Updates

    /// Records an observed player position within the current part.
    public mutating func update(offsetInPart: TimeInterval) {
        guard let part = currentPart else { return }
        self.offsetInPart = min(max(0, offsetInPart), part.duration)
    }

    /// Moves to an absolute position in item time.
    ///
    /// Returns whether the part changed, because that is what tells the engine
    /// whether it has to load a different file or can simply seek.
    @discardableResult
    public mutating func seek(toItemTime itemTime: TimeInterval) -> Bool {
        guard let located = timeline.locate(itemTime) else { return false }
        let changedPart = located.part.index != partIndex
        partIndex = located.part.index
        offsetInPart = located.offsetInPart
        return changedPart
    }

    /// Steps forward or back by a number of seconds, in item time.
    ///
    /// Deliberately item-relative: skipping back 30 seconds from ten seconds
    /// into chapter nine must land in chapter eight, not at the start of the
    /// current file.
    @discardableResult
    public mutating func skip(by seconds: TimeInterval) -> Bool {
        seek(toItemTime: itemTime + seconds)
    }

    /// Advances to the next part, at its start.
    @discardableResult
    public mutating func advanceToNextPart() -> Bool {
        guard let next = timeline.part(after: partIndex) else { return false }
        partIndex = next.index
        offsetInPart = 0
        return true
    }

    /// Swaps in a new timeline for the same item — used when a download lands
    /// mid-playback and a part's source changes from remote to local.
    ///
    /// Position is preserved in item time, which is the whole point: the user
    /// should not notice.
    public mutating func replaceTimeline(_ timeline: Timeline) {
        let position = itemTime
        self.timeline = timeline
        seek(toItemTime: position)
    }
}
