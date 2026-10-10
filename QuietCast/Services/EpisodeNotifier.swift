import Foundation
import QuietCastCore
import UserNotifications
import os

/// Posts the "new episode" notifications.
///
/// **These are local notifications, not push.** QuietCast has no backend and no
/// accounts by design, and a self-hosted Audiobookshelf cannot reach APNs
/// without a push provider holding device tokens — so there is nothing to push
/// *from*. Instead the device wakes periodically, asks the listener's own server
/// what is new, and raises the notification itself.
///
/// The honest consequence, which the settings screen also says: iOS decides when
/// background refresh runs, learning from when the app is normally opened. A new
/// episode is announced within a few hours of publishing, not at the moment it
/// publishes. Nothing here can change that, and claiming otherwise in the UI
/// would be the kind of promise that gets an app deleted.
///
/// Thin on purpose — every decision it acts on (what is new, what to say, what
/// has already been said) is in `QuietCastCore` where tests can reach it.
@MainActor
final class EpisodeNotifier {

    private let centre: UNUserNotificationCenter
    private let announced: AnnouncedEpisodes
    /// What the system currently allows. A seam for the tests, which cannot
    /// grant or refuse permission on a real notification centre.
    private let currentAuthorisation: @MainActor () async -> UNAuthorizationStatus
    /// Hands one request to the system. The same seam, for the same reason.
    private let post: @MainActor (UNNotificationRequest) async throws -> Void

    private static let log = Logger(
        subsystem: "uk.co.quietlyuseful.quietcast",
        category: "notifications"
    )

    init(
        centre: UNUserNotificationCenter = .current(),
        announced: AnnouncedEpisodes = AnnouncedEpisodes(),
        currentAuthorisation: (@MainActor () async -> UNAuthorizationStatus)? = nil,
        post: (@MainActor (UNNotificationRequest) async throws -> Void)? = nil
    ) {
        self.centre = centre
        self.announced = announced
        self.currentAuthorisation = currentAuthorisation ?? {
            await centre.notificationSettings().authorizationStatus
        }
        self.post = post ?? { try await centre.add($0) }
    }

    // MARK: - Permission

    var authorizationStatus: UNAuthorizationStatus {
        get async { await currentAuthorisation() }
    }

    /// Asks, once, and reports whether it may post.
    ///
    /// Called from the settings toggle rather than at launch: a permission
    /// prompt for a feature nobody has asked for is how an app gets its
    /// notifications turned off wholesale, and there is no second chance at it.
    @discardableResult
    func requestAuthorization() async -> Bool {
        do {
            // No `.badge`. It was asked for and never set or cleared: a
            // permission requested for nothing, in the one prompt the app gets.
            return try await centre.requestAuthorization(options: [.alert, .sound])
        } catch {
            Self.log.error(
                "Notification authorisation failed: \(LogSafe.describe(error), privacy: .public)"
            )
            return false
        }
    }

    /// Whether the system will show what this posts.
    ///
    /// `.provisional` is permission to deliver quietly to Notification Centre,
    /// which is exactly what these are for, and `.ephemeral` is the App Clip
    /// equivalent. Only `.authorized` used to count, so a provisional grant
    /// announced nothing at all.
    static func mayPost(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        case .denied, .notDetermined: false
        @unknown default: false
        }
    }

    // MARK: - Posting

    /// Announces whatever of these has not been announced before.
    ///
    /// - Returns: how many notifications were posted, for the log.
    @discardableResult
    func announce(_ episodes: [NewEpisode]) async -> Int {
        guard !episodes.isEmpty else { return 0 }
        guard Self.mayPost(await authorizationStatus) else {
            // Denied or never asked. Silently doing nothing is right: the sweep
            // still ran and still downloaded, and nagging about a permission is
            // the settings screen's job, not a background task's.
            return 0
        }

        let fresh = announced.unannounced(from: episodes)
        guard !fresh.isEmpty else { return 0 }

        let announcements = EpisodeAnnouncements.build(for: fresh)
        var posted: [EpisodeAnnouncement] = []
        for announcement in announcements {
            let content = UNMutableNotificationContent()
            content.title = announcement.title
            content.body = announcement.body
            content.sound = .default
            // What a tap opens: `EpisodeNotificationRoute` reads it back, and
            // `NotificationResponder` acts on it.
            content.userInfo = EpisodeNotificationRoute.userInfo(for: announcement)
            // `trigger: nil` delivers immediately. The app is already awake in
            // the background having just asked the server; scheduling it for
            // later would only add a way for it to be lost.
            let request = UNNotificationRequest(
                identifier: announcement.identifier,
                content: content,
                trigger: nil
            )
            do {
                try await post(request)
                posted.append(announcement)
            } catch {
                Self.log.error(
                    "Could not post announcement: \(LogSafe.describe(error), privacy: .public)"
                )
            }
        }

        // **Only what actually posted.** This used to remember every fresh
        // episode whatever happened above, the opposite of what its comment
        // promised: a post the system refused was never tried again. A summary
        // stands for every episode it counts, so its success covers them all.
        let delivered = fresh.filter { episode in
            posted.contains { $0.episodeID == nil || $0.episodeID == episode.id }
        }
        announced.remember(delivered)
        Self.log.info(
            """
            Posted \(posted.count, privacy: .public) of \(announcements.count, privacy: .public) \
            notification(s) for \(fresh.count, privacy: .public) new episode(s)
            """
        )
        return posted.count
    }
}
