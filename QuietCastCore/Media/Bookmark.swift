import Foundation

/// A named position inside an item, saved by the listener.
///
/// Distinct from `Chapter`, which the *publisher* supplies and the listener
/// cannot change. A bookmark is "the bit I want to find again" — a passage worth
/// re-reading, or where the plot turned.
///
/// Audiobookshelf stores these per user and keys them by `(libraryItemId, time)`
/// rather than by an id of their own, which is why removal takes a time rather
/// than an identifier.
public struct Bookmark: Hashable, Codable, Sendable, Identifiable {
    /// The item this belongs to.
    public let itemID: MediaID
    /// Position in *item time*, seconds.
    public let time: TimeInterval
    public let title: String
    public let createdAt: Date?

    /// Composed, because the server has no id for a bookmark — the pair is the
    /// identity, and it is also what deletion needs.
    public var id: String { "\(itemID.description)#\(Int(saturating: time))" }

    public init(
        itemID: MediaID,
        time: TimeInterval,
        title: String,
        createdAt: Date? = nil
    ) {
        self.itemID = itemID
        self.time = time
        self.title = title
        self.createdAt = createdAt
    }
}
