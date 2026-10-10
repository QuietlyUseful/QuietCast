import Foundation

/// An episode that has appeared since the last time anyone looked.
///
/// Carries the show's title alongside the episode rather than relying on
/// `MediaEntry.subtitle`, because for an episode that subtitle is not the show.
/// Audiobookshelf's *recent episodes* endpoint fills it with `showTitle`, but
/// the per-show browse this sweep actually uses fills it with the episode's
/// published description. A notification built from the subtitle would therefore
/// read "New episode available — In this week's episode, we discuss…" for
/// exactly the path that produces it.
public struct NewEpisode: Equatable, Sendable, Identifiable {
    public let showTitle: String
    public let episode: MediaEntry

    public var id: MediaID { episode.id }

    public init(showTitle: String, episode: MediaEntry) {
        self.showTitle = showTitle
        self.episode = episode
    }
}
