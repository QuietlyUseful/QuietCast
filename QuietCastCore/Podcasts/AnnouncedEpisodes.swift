import Foundation

/// Which episodes have already been announced.
///
/// The sweep's date baseline is *almost* enough on its own: an episode published
/// before the last sweep is not new, so it is not announced again. What that
/// misses is that the two dates come from different clocks. `publishedAt` is
/// whatever the server said; the baseline is this device's `Date()`. A server
/// running a few minutes ahead — or a listener whose phone has just come back
/// from a different timezone with the clock not yet settled — produces episodes
/// that stay newer than every subsequent baseline, and those get announced on
/// every sweep, for ever.
///
/// So the baseline decides what is *worth fetching*, and this decides what has
/// already been *said*. Cheap insurance against the failure mode that would
/// otherwise read as "it told me about the same episode four times".
@MainActor
public struct AnnouncedEpisodes {

    /// Enough to cover any plausible backlog without growing without bound.
    /// Episodes older than this many announcements are ones the baseline is
    /// certainly filtering already.
    public static let limit = 200

    private static let key = "quietcast.podcasts.announcedEpisodes"

    private let defaults: any KeyValueStore

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
    }

    /// Newest last.
    public var identifiers: [String] {
        defaults.stringArray(forKey: Self.key) ?? []
    }

    /// The subset of `episodes` that has not been announced before.
    public func unannounced(from episodes: [NewEpisode]) -> [NewEpisode] {
        let seen = Set(identifiers)
        return episodes.filter { !seen.contains($0.episode.id.description) }
    }

    /// Records these as announced, keeping the most recent `limit`.
    public func remember(_ episodes: [NewEpisode]) {
        guard !episodes.isEmpty else { return }
        var kept = identifiers
        for episode in episodes {
            let id = episode.episode.id.description
            // Move an existing entry to the newest end rather than duplicating,
            // so re-announcing after a reset does not consume two slots.
            kept.removeAll { $0 == id }
            kept.append(id)
        }
        defaults.set(Array(kept.suffix(Self.limit)), forKey: Self.key)
    }

    /// Forgets everything, so the next sweep may announce afresh. Paired with
    /// `PodcastAutoDownloader.reset()`, which forgets the date baseline.
    public func reset() {
        defaults.removeObject(forKey: Self.key)
    }
}
