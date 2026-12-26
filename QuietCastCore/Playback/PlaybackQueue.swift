import Foundation

/// What happens when the queue runs out.
public enum RepeatMode: String, CaseIterable, Codable, Sendable {
    case off
    /// Start the queue again from the top.
    case all
    /// Replay the current item forever.
    case one

    public var symbolName: String {
        switch self {
        case .off, .all: "repeat"
        case .one: "repeat.1"
        }
    }
}

/// The ordered list of things to play.
///
/// Holds `MediaEntry` rather than `PlaybackItem`: resolving an item costs a
/// round trip for some servers, and a 500-track playlist should not resolve 500
/// of them to be queued. The controller resolves one ahead of what is playing.
///
/// Shuffle is modelled as a permutation of indices rather than by reordering
/// `entries`, so turning it off restores the original order exactly — including
/// for the item currently playing, which stays put.
public struct PlaybackQueue: Equatable, Sendable {
    public private(set) var entries: [MediaEntry]
    /// Position within `order`, not within `entries`.
    public private(set) var position: Int
    public private(set) var order: [Int]
    public private(set) var isShuffled: Bool
    /// What the listener chose, for music. See `repeatInEffect`.
    public var repeatMode: RepeatMode

    /// The repeat that applies to what is playing: none, for a book or an
    /// episode.
    ///
    /// **Repeat is a music control, and it is carried from one queue to the
    /// next.** Neither the book player nor the car offers it for spoken word,
    /// so one left on from an album was invisible there, and a book is a queue
    /// of one: it was its own next item, and its end rolled back to the last
    /// place saved (§3.102). The choice is kept, for the next album.
    public var repeatInEffect: RepeatMode {
        current?.id.kind.isSpokenWord == true ? .off : repeatMode
    }

    public init(
        entries: [MediaEntry] = [],
        startingAt index: Int = 0,
        repeatMode: RepeatMode = .off
    ) {
        self.entries = entries
        self.repeatMode = repeatMode
        isShuffled = false
        order = Array(entries.indices)
        position = entries.isEmpty ? 0 : min(max(0, index), entries.count - 1)
    }

    /// A queue exactly as it was saved: its entries in their own order, the
    /// order they play in, where it had got to, and whether that order is a
    /// shuffle. See `PlaybackSnapshot.restoredQueue(repeating:)`.
    ///
    /// An `order` that is not a permutation of the entries is not an order,
    /// and a file can hold anything, so that falls back to the entries as
    /// they stand, unshuffled, at the same position.
    public static func restoring(
        entries: [MediaEntry],
        order: [Int],
        position: Int,
        isShuffled: Bool,
        repeatMode: RepeatMode
    ) -> PlaybackQueue {
        var queue = PlaybackQueue(entries: entries, startingAt: position, repeatMode: repeatMode)
        guard order.count == entries.count, Set(order) == Set(entries.indices) else { return queue }
        queue.order = order
        queue.position = entries.isEmpty ? 0 : min(max(0, position), order.count - 1)
        queue.isShuffled = isShuffled
        return queue
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public var current: MediaEntry? {
        guard order.indices.contains(position) else { return nil }
        return entries[order[position]]
    }

    /// Every entry, in the order it will actually play.
    ///
    /// Shuffle lives in `order`, so this is the only form in which a queue can
    /// be handed to something that does not know about that indirection —
    /// persistence, in particular.
    public var playOrder: [MediaEntry] {
        order.map { entries[$0] }
    }

    /// What follows, in play order.
    public var upNext: [MediaEntry] {
        upNextSlots.map(\.entry)
    }

    /// What follows, each paired with the index into `entries` that identifies
    /// that **slot** rather than that track.
    ///
    /// **An offset into `upNext` is not a stable way to name a row, and a
    /// `MediaID` is not a unique one.** A list built from offsets goes stale
    /// the moment the queue advances: `jumpToUpNext` resolves an offset as
    /// `position + 1 + offset`, so every track boundary shifts what each row
    /// means underneath whoever is reading it. That is invisible on the phone,
    /// where the list is a live SwiftUI view that rebuilds — and permanent in
    /// CarPlay, where the template is built once and pushed. Read the fourth
    /// row, glance at the road, tap it, get the fifth.
    ///
    /// An id cannot replace it either: a queue can legitimately hold the same
    /// track twice, so an id names a track while only an `entries` index names
    /// a position. That index does not move as `position` does, which is the
    /// whole property being asked for here.
    public var upNextSlots: [(index: Int, entry: MediaEntry)] {
        guard position + 1 < order.count else { return [] }
        return order[(position + 1)...].map { (index: $0, entry: entries[$0]) }
    }

    /// The next entry without consuming it — what the controller pre-loads to
    /// make the transition gapless.
    public var peekNext: MediaEntry? {
        switch repeatInEffect {
        case .one:
            return current
        case .all where position + 1 >= order.count:
            return order.first.map { entries[$0] }
        case .off, .all:
            guard position + 1 < order.count else { return nil }
            return entries[order[position + 1]]
        }
    }

    // MARK: - Moving

    @discardableResult
    public mutating func advance() -> MediaEntry? {
        guard !entries.isEmpty else { return nil }

        switch repeatInEffect {
        case .one:
            return current
        case .all where position + 1 >= order.count:
            position = 0
            return current
        case .off, .all:
            guard position + 1 < order.count else { return nil }
            position += 1
            return current
        }
    }

    /// Steps back. Returns `nil` at the start of the queue with repeat off,
    /// which the controller treats as "restart the current item" — the same
    /// behaviour every music player has.
    @discardableResult
    public mutating func goBack() -> MediaEntry? {
        guard !entries.isEmpty else { return nil }

        if position > 0 {
            position -= 1
            return current
        }
        if repeatInEffect == .all {
            position = order.count - 1
            return current
        }
        return nil
    }

    public mutating func jump(to entryIndex: Int) -> MediaEntry? {
        guard entries.indices.contains(entryIndex),
              let orderPosition = order.firstIndex(of: entryIndex)
        else { return nil }
        position = orderPosition
        return current
    }

    // MARK: - Shuffle

    /// Shuffles what has not played yet, leaving the current item in place.
    ///
    /// Reshuffling from the top would restart the track the user is listening
    /// to, which is never what pressing shuffle means.
    public mutating func setShuffled(_ shuffled: Bool) {
        guard shuffled != isShuffled, !entries.isEmpty else {
            isShuffled = shuffled
            return
        }

        let currentEntryIndex = order.indices.contains(position) ? order[position] : 0

        if shuffled {
            var remaining = Array(entries.indices).filter { $0 != currentEntryIndex }
            remaining.shuffle()
            order = [currentEntryIndex] + remaining
            position = 0
        } else {
            order = Array(entries.indices)
            position = order.firstIndex(of: currentEntryIndex) ?? 0
        }

        isShuffled = shuffled
    }

    // MARK: - Editing

    public mutating func append(_ entry: MediaEntry) {
        entries.append(entry)
        order.append(entries.count - 1)
    }

    /// Inserts directly after whatever is playing.
    public mutating func playNext(_ entry: MediaEntry) {
        entries.append(entry)
        let newIndex = entries.count - 1
        let insertAt = min(position + 1, order.count)
        order.insert(newIndex, at: insertAt)
    }

    public mutating func clear() {
        entries = []
        order = []
        position = 0
    }

    /// Replaces every copy of an entry, keeping its place in the order.
    ///
    /// The queue holds `MediaEntry` values, and `isFavourite` is one of their
    /// fields — so favouriting from the player has to write the new value back
    /// or the star reverts the moment the view re-reads the queue. Every copy,
    /// because the same track can legitimately appear twice in one queue.
    public mutating func replace(_ id: MediaID, with entry: MediaEntry) {
        for index in entries.indices where entries[index].id == id {
            entries[index] = entry
        }
    }

    // MARK: - Editing Up Next

    /// Editing is expressed in **offsets into `upNext`**, not positions in
    /// `order` and not indices into `entries`.
    ///
    /// That is the only one of the three a listener can point at: Up Next is
    /// what the screen shows. It also sidesteps the question of what removing
    /// the currently playing item would mean — you cannot, because it is not in
    /// `upNext`.
    ///
    /// The bookkeeping is the reason these belong here rather than in a view.
    /// `order` holds indices into `entries`, so deleting an entry invalidates
    /// every index above it and they all have to be remapped.
    public mutating func removeFromUpNext(at offset: Int) {
        // `offset >= 0` is load-bearing, not defensive. Without it a negative
        // offset walks back past the current item and deletes whatever is
        // playing — which is the one thing this API promises cannot happen.
        guard offset >= 0 else { return }
        let orderPosition = position + 1 + offset
        guard order.indices.contains(orderPosition) else { return }

        let entryIndex = order.remove(at: orderPosition)
        entries.remove(at: entryIndex)

        // Everything that pointed above the hole now points one too high.
        for index in order.indices where order[index] > entryIndex {
            order[index] -= 1
        }
    }

    /// Reorders within Up Next. Only `order` changes — `entries` is untouched,
    /// which is what keeps shuffle reversible.
    public mutating func moveUpNext(from source: Int, to destination: Int) {
        guard source >= 0, destination >= 0 else { return }
        let from = position + 1 + source
        // `onMove` hands back an insertion point, which is one past the end when
        // dragging to the bottom.
        let to = position + 1 + destination
        guard order.indices.contains(from),
              to >= position + 1, to <= order.count, from != to
        else { return }

        let moved = order.remove(at: from)
        order.insert(moved, at: to > from ? to - 1 : to)
    }
}
