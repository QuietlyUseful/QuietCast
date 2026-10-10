import SwiftUI
import QuietCastCore

/// Says what a Download tap did, the same way on every screen.
///
/// The decision is `DownloadManager.toggle`'s; this is only the voice. A tap
/// that does nothing visible is a bug (design system §9), and five screens
/// used to produce one whenever the server did not answer.
@MainActor
enum QuietDownloadFeedback {
    static func present(_ outcome: DownloadRequestOutcome, on router: AppRouter) {
        switch outcome {
        case .removed:
            QuietHaptics.removal.play()
            router.showToast("Download removed")
        case .queued:
            QuietHaptics.toggle.play()
            router.showToast("Downloading")
        case .nothingNeeded:
            router.showToast("Already downloaded")
        case .unreachable:
            QuietHaptics.failure.play()
            router.showToast("Can't reach your server", isFailure: true)
        case .needsPro:
            // Not a failure and not a toast: the tap asked for something the
            // free downloads no longer cover, and the answer is what it
            // costs. No haptic either; nothing happened yet.
            router.route(to: .pro(.downloads))
        }
    }
}
