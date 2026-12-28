import Foundation

/// The speed the listener last chose for each book and for each show (1.4).
///
/// **One speed for everything is wrong for spoken word.** A narrator who
/// reads slowly wants 1.4×, the next book's does not, and a chat show bears
/// 1.8× where a drama bears none; with a single setting, every change of book
/// was a trip to the speed sheet, and coming back to the first book another.
/// Asked for on the Audiobookshelf app's tracker since 2024 and by every
/// spoken-word listener in the 1.4 research.
///
/// What is remembered is what the listener chose, under what they chose it
/// for: a book by itself, and an episode by its **show**, so the next episode
/// starts as the last one was left. An episode's id is its show's with the
/// episode beside it (`MediaID.subID`), so the show is read from the id and
/// nothing has to be looked up.
///
/// **Music is never remembered**: nobody chooses a speed for one album.
///
/// Kept on the phone only. **Not filed under the server's id**: a sign-in
/// under a new identity would orphan the lot, and this is the one thing here
/// keyed by an item that can simply not be (§3.53); there is one server of
/// each kind.
@MainActor
public final class SpeedMemory {
    struct Entry: Codable, Equatable {
        var speed: Double
        var chosen: Date
    }

    static let storageKey = "quietcast.speedMemory"
    /// More than anyone has part way through at once. The least recently
    /// chosen go first.
    static let most = 300

    private let defaults: any KeyValueStore
    private var entries: [String: Entry]

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// What a speed is remembered under, or `nil` for something whose speed
    /// is not remembered.
    public nonisolated static func key(for id: MediaID) -> String? {
        switch id.kind {
        case .music: nil
        case .audiobook, .podcast: "\(id.kind.rawValue):\(id.remoteID)"
        }
    }

    /// The speed chosen for this book, or for this episode's show.
    public func speed(for id: MediaID) -> PlaybackSpeed? {
        Self.key(for: id).flatMap { entries[$0] }.map { PlaybackSpeed($0.speed) }
    }

    /// Records the listener's choice.
    ///
    /// - Parameter usual: the listener's default speed. A book put back to it
    ///   is forgotten rather than remembered at it, so it follows the default
    ///   if that is changed later, as a book never touched does.
    public func remember(_ speed: PlaybackSpeed, for id: MediaID, usual: PlaybackSpeed, now: Date = Date()) {
        guard let key = Self.key(for: id) else { return }
        if speed == usual {
            guard entries.removeValue(forKey: key) != nil else { return }
        } else {
            guard entries[key]?.speed != speed.rawValue else { return }
            entries[key] = Entry(speed: speed.rawValue, chosen: now)
            if entries.count > Self.most {
                let oldest = entries.sorted { $0.value.chosen < $1.value.chosen }.prefix(entries.count - Self.most)
                for (key, _) in oldest { entries.removeValue(forKey: key) }
            }
        }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.storageKey) }
    }

    var count: Int { entries.count }
}
