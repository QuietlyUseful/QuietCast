import Foundation

/// One notification, ready to post.
///
/// Deliberately free of `UserNotifications` so the decision that produces it can
/// be tested without a notification centre — and so the rule about *what to say*
/// lives beside the rule about what is new, rather than in a view.
public struct EpisodeAnnouncement: Equatable, Sendable {
    /// Stable across sweeps, so posting the same announcement twice replaces it
    /// rather than stacking a duplicate on the lock screen.
    public let identifier: String
    public let title: String
    public let body: String
    /// What tapping it should open. `nil` for a summary, which opens the app.
    public let episodeID: MediaID?
    /// The show's name, so the page a tap opens has a title before the server
    /// has answered. See `EpisodeNotificationRoute`.
    public let showTitle: String?

    public init(
        identifier: String,
        title: String,
        body: String,
        episodeID: MediaID?,
        showTitle: String? = nil
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.episodeID = episodeID
        self.showTitle = showTitle
    }
}

public enum EpisodeAnnouncements {

    /// Above this many, the lock screen gets one line instead of a pile.
    ///
    /// A single show that publishes daily is fine either way; the case this
    /// exists for is the first sweep after a week away, where every show has
    /// something and announcing each one individually would bury everything else
    /// on the lock screen behind an app the listener did not open.
    public static let individualLimit = 3

    /// How many show names a summary spells out before it starts counting.
    static let namedShowsInSummary = 2

    /// Builds what to post for a set of newly-found episodes.
    ///
    /// Through `CoreStrings`, which this used to bypass: every title and body
    /// was a plain Swift string, so the lock screen read English in all nine
    /// other languages the app ships. `locale` exists for the tests (see
    /// `CoreStrings.text`); the app passes nothing and gets the reader's own.
    ///
    /// - Returns: One announcement per episode when there are few, otherwise a
    ///   single summary. Empty for no episodes — the caller posts nothing rather
    ///   than an empty notification, which is the bug this replaces a `Bool`
    ///   with a list to avoid.
    public static func build(for episodes: [NewEpisode], locale: Locale? = nil) -> [EpisodeAnnouncement] {
        guard !episodes.isEmpty else { return [] }

        if episodes.count <= individualLimit {
            return episodes.map { new in
                EpisodeAnnouncement(
                    identifier: "episode.\(new.episode.id.description)",
                    title: CoreStrings.text("New episode available", locale: locale),
                    // Show first: it is what the listener recognises, and on a
                    // lock screen the line is truncated from the right.
                    body: "\(new.showTitle) · \(new.episode.title)",
                    episodeID: new.episode.id,
                    showTitle: new.showTitle
                )
            }
        }

        return [
            EpisodeAnnouncement(
                // One identifier for the summary slot, so a later sweep's
                // summary replaces an earlier unread one instead of adding to
                // it. Two "6 new episodes" notifications side by side would be
                // worse than either alone.
                identifier: "episodes.summary",
                title: CoreStrings.text("\(episodes.count) new episodes", locale: locale),
                body: summaryBody(for: episodes, locale: locale),
                episodeID: nil
            )
        ]
    }

    /// "Across A, B and 3 others" — de-duplicated, and in the order they were
    /// found, which is newest-first from the server.
    static func summaryBody(for episodes: [NewEpisode], locale: Locale? = nil) -> String {
        var shows: [String] = []
        for episode in episodes where !shows.contains(episode.showTitle) {
            shows.append(episode.showTitle)
        }

        switch shows.count {
        case 0:
            return CoreStrings.text("Tap to see what's new.", locale: locale)
        case 1:
            return CoreStrings.text("From \(shows[0]).", locale: locale)
        case 2:
            return CoreStrings.text("Across \(shows[0]) and \(shows[1]).", locale: locale)
        case 3:
            return CoreStrings.text("Across \(shows[0]), \(shows[1]) and \(shows[2]).", locale: locale)
        default:
            // Always plural, and that is a fact rather than an oversight: this
            // branch is only reached from four shows upward, and two are named,
            // so the remainder is never fewer than two. Three shows are named in
            // full above, because "Across A, B and 1 other" is a worse sentence
            // than "Across A, B and C" — and naming three then counting one
            // would be sillier still. `summaryNamesEveryShowOrCountsAtLeastTwo`
            // pins the invariant so a change to `namedShowsInSummary` fails a
            // test rather than shipping "and 1 others".
            let named = shows.prefix(namedShowsInSummary).joined(separator: ", ")
            return CoreStrings.text(
                "Across \(named) and \(shows.count - namedShowsInSummary) others.",
                locale: locale
            )
        }
    }
}
