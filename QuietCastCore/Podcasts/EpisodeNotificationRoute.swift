import Foundation

/// What a new-episode notification carries, and where tapping it leads.
///
/// **The notification has always carried the episode, and nothing read it.**
/// `EpisodeNotifier` put `episodeID` into `userInfo` from the start, and the app
/// had no `UNUserNotificationCenterDelegate`, so a tap only ever opened whatever
/// screen was last showing. That is the shape state-of-the-app §6 names: correct
/// data sitting unused beside the behaviour it was written for.
///
/// A tap opens the **show**, not the episode, and does not start audio. On the
/// phone an episode row plays when tapped, but a notification is not a row the
/// listener chose from a list: it is the app speaking first, and audio starting
/// because a banner was touched on the way to something else would be a
/// surprise. The show's page lists the new episode at the top, one tap from
/// playing.
public enum EpisodeNotificationRoute {

    static let episodeKey = "episodeID"
    static let showTitleKey = "showTitle"

    /// The `userInfo` for one announcement. Empty for a summary, which has no
    /// single show to open and opens the app as it was.
    public static func userInfo(for announcement: EpisodeAnnouncement) -> [String: String] {
        guard let episode = announcement.episodeID else { return [:] }
        var info = [episodeKey: episode.description]
        if let show = announcement.showTitle { info[showTitleKey] = show }
        return info
    }

    /// The show a tapped notification should open, or `nil` when it names
    /// nothing this app can open.
    ///
    /// `nil` covers a summary, a notification from a build that wrote something
    /// else, and an identifier that no longer parses. It does not, and cannot,
    /// cover a show that has since been removed from the server: that is only
    /// known once the server is asked, and the show's own page already says
    /// when it cannot load, which is the honest place for it.
    public static func show(from userInfo: [AnyHashable: Any]) -> MediaEntry? {
        guard let raw = userInfo[episodeKey] as? String,
              let episode = MediaID(raw),
              episode.kind == .podcast
        else { return nil }
        let show = MediaID(serverID: episode.serverID, kind: .podcast, remoteID: episode.remoteID)
        let title = (userInfo[showTitleKey] as? String) ?? ""
        return MediaEntry(id: show, role: .podcast, title: title)
    }
}
