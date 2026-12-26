import Foundation
import QuietCastCore
import UserNotifications

/// Answers the notification centre for the app: whether to show a banner while
/// the app is open, and what a tap on one should open.
///
/// **There was no delegate at all**, and both halves of that were bugs.
///
/// - Without `willPresent`, iOS suppresses a notification posted while the app
///   is in the foreground. The podcast sweep runs on every return to the
///   foreground, so that was the commonest place an announcement was made, and
///   `AnnouncedEpisodes` recorded it as said. The listener never saw it and
///   never would.
/// - Without `didReceive`, the `episodeID` every notification carried was read
///   by nothing, and a tap opened whatever screen had last been showing.
///
/// Set in `QuietCastApp.init`, which is before launch finishes: a tap that
/// launches the app is delivered to whatever delegate exists by then, and one
/// set later misses it.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate {

    /// A banner, a place in Notification Centre, and the sound, the same as
    /// when the app is closed. Nothing is gained by hiding an announcement
    /// from someone because they happen to be looking at the app.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        // Read here, off the main actor, because `userInfo` is not `Sendable`;
        // only the resulting `MediaEntry` crosses over.
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        if let kind = SignInNotifier.kind(from: response.notification.request.content.userInfo) {
            await MainActor.run { AppRouter.shared.route(to: .signIn(kind)) }
            return
        }
        guard let show = EpisodeNotificationRoute.show(from: response.notification.request.content.userInfo)
        else { return }
        await MainActor.run { AppRouter.shared.open(show) }
    }
}
