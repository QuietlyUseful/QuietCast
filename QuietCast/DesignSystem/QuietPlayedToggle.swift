import SwiftUI
import QuietCastCore

/// Marks something played or unplayed, and says which.
///
/// Six places did this and only Home said so. On a show's page, Mark as played
/// sits on the same trailing swipe as Download, both green icon buttons, so a
/// tap on the wrong one marked an episode played with nothing on screen to
/// say it had happened (seen in a device log, 2026-09-26: a progress PATCH for
/// an episode the listener had not touched). The haptic stays with the button
/// that was pressed; this is the half every caller was missing.
@MainActor
enum QuietPlayedToggle {
    static func toggle(_ entry: MediaEntry, progress: ProgressCoordinator, router: AppRouter) async {
        let wasFinished = progress.progress(for: entry.id)?.isFinished ?? false
        await progress.setFinished(!wasFinished, for: entry.id, duration: entry.duration)
        router.showToast(wasFinished ? "Marked as unplayed" : "Marked as played")
    }
}
