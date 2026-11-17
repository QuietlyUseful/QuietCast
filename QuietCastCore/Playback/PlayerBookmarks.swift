import Foundation
import Observation

/// The spoken player's bookmarks, moved from iOS's `SpokenPlayerView` so
/// Android's player keeps them the same way: whether they are offered, the
/// list for what is playing, and adding or removing one on the server.
/// Bookmarks live on Audiobookshelf, per user, keyed by item and time.
@MainActor
@Observable
public final class PlayerBookmarks {
    public private(set) var bookmarks: [Bookmark] = []
    /// Whether the last attempt to load failed, so the list can say so: an
    /// empty list after a failed request reads as "you have no bookmarks",
    /// which is false.
    public private(set) var failedToLoad = false

    @ObservationIgnored private let services: AppServices

    public init(services: AppServices) {
        self.services = services
    }

    /// Bookmarks belong to a whole Audiobookshelf item, and a podcast episode
    /// is not one (`PlayerDisplay.offersBookmarks`).
    public var isOffered: Bool {
        PlayerDisplay.offersBookmarks(
            for: services.player.item,
            capabilities: services.servers.connection(kind: .audiobookshelf)?.capabilities
        )
    }

    private var server: (any MediaServer)? {
        services.player.item.flatMap { services.servers.server(providing: $0.id.kind) }
    }

    /// The list for what is playing, again; call when the item changes.
    public func load() async {
        guard isOffered, let item = services.player.item, let server else {
            bookmarks = []
            failedToLoad = isOffered && services.player.item != nil
            return
        }
        do {
            bookmarks = try await server.bookmarks(for: item.id)
            failedToLoad = false
        } catch {
            // Kept as they were rather than blanked: see `failedToLoad`.
            failedToLoad = true
        }
    }

    /// A bookmark where playback is, named after where it is: prompting for a
    /// title at the moment the listener wanted to keep listening is worse,
    /// and it can be renamed on the server.
    ///
    /// - Returns: what to say when the server refused it, nil once saved. A
    ///   success announced before the request was sent once called a refused
    ///   bookmark saved.
    public func add() async -> String? {
        guard let item = services.player.item, let server else { return nil }
        let time = services.player.itemTime
        let title = Self.title(at: time, chapter: services.player.currentChapter)
        var failure: String?
        do {
            _ = try await server.addBookmark(item.id, at: time, title: title)
        } catch {
            failure = CoreStrings.text("Couldn't save the bookmark")
        }
        await load()
        return failure
    }

    /// - Returns: what to say when the server refused, nil once removed.
    public func remove(_ bookmark: Bookmark) async -> String? {
        guard let server else { return nil }
        var failure: String?
        do {
            try await server.removeBookmark(bookmark.itemID, at: bookmark.time)
        } catch {
            failure = CoreStrings.text("Couldn't remove the bookmark")
        }
        await load()
        return failure
    }

    /// The chapter's title where there is one, otherwise the time.
    public nonisolated static func title(at time: TimeInterval, chapter: Chapter?) -> String {
        chapter?.title ?? Timecode.short(time)
    }
}
