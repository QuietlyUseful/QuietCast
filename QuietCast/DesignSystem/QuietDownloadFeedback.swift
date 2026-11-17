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
        // The words are Core's (`DownloadRequestOutcome.message`), Android's
        // too; the haptics and the toast are this app's.
        guard let message = outcome.message(freeDownloadsLeft: router.freeDownloadsToMention()) else {
            // Not a failure and not a toast: the tap asked for something the
            // free downloads no longer cover, and the answer is what it costs.
            router.route(to: .pro(.downloads))
            return
        }
        switch outcome {
        case .removed: QuietHaptics.removal.play()
        case .queued: QuietHaptics.toggle.play()
        case .unreachable: QuietHaptics.failure.play()
        case .nothingNeeded, .needsPro: break
        }
        router.showToast(translated: message, isFailure: outcome.isFailure)
    }
}
