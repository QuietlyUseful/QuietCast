import UIKit
import QuietCastCore

/// The one thing a SwiftUI `App` cannot receive without a UIKit delegate: iOS
/// waking the app to hand over finished background downloads.
///
/// Deliberately nothing else. Everything the handler needs lives in
/// `DownloadManager` and `AppServices`, where it can be tested; this only
/// passes the system's completion handler across.
final class QuietCastAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let accepted = AppServices.shared.downloads.handleBackgroundEvents(
            forSession: identifier,
            completion: completionHandler
        )
        // A session this app does not know: nothing will ever finish it, so it
        // is finished now rather than left for iOS to wait on.
        if !accepted { completionHandler() }
    }
}
