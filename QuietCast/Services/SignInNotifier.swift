import Foundation
import QuietCastCore
import UIKit
import UserNotifications

/// Tells the listener a server wants its password again, when the app is not
/// on screen to say so itself (§3.99).
///
/// Local, like every notification here, and only with permission already
/// given for new episodes: this never asks. Without it the "Sign in" strip is
/// waiting on Home, Library and Search, and the player and the car say it at
/// the moment something will not play.
@MainActor
final class SignInNotifier {
    private let reminder = SignInReminder()
    nonisolated private static let kindKey = "signInKind"

    func start(services: AppServices) {
        services.servers.onSignInNeeded = { [weak self] connection in
            self?.remind(about: connection)
        }
    }

    private func remind(about connection: ServerStore.Connection) {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard EpisodeNotifier.mayPost(settings.authorizationStatus),
                  reminder.shouldRemind(
                      server: connection.id,
                      isOnScreen: UIApplication.shared.applicationState == .active
                  )
            else { return }
            let kind = connection.descriptor.kind
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Sign in to \(kind.displayName) again")
            content.body = String(localized: "Your sign-in expired, so only what you've downloaded will play.")
            content.sound = .default
            content.userInfo = [Self.kindKey: kind.rawValue]
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "sign-in-\(connection.id)", content: content, trigger: nil)
            )
        }
    }

    /// The server a tapped notification is about, if it is one of these.
    nonisolated static func kind(from userInfo: [AnyHashable: Any]) -> ServerKind? {
        (userInfo[kindKey] as? String).flatMap(ServerKind.init(rawValue:))
    }
}
