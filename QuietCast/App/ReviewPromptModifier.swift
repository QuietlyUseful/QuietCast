import SwiftUI
import StoreKit
import QuietCastCore

extension View {
    /// Raises the App Store review prompt at a moment the app has earned.
    ///
    /// Applied once, at the root. `ReviewPrompt` holds the rule and the state;
    /// everything here is about *when* to ask it, which is the only part that
    /// needs a scene.
    func quietReviewPrompt(_ prompt: ReviewPrompt, isReady: Bool) -> some View {
        modifier(QuietReviewPromptModifier(prompt: prompt, isReady: isReady))
    }
}

private struct QuietReviewPromptModifier: ViewModifier {
    let prompt: ReviewPrompt
    /// Onboarding finished and launch work done. A prompt over the splash, or
    /// over the "connect a server" flow, would be asking somebody to rate an
    /// app they have not used yet.
    let isReady: Bool

    /// The system's own prompt. It reports nothing back — not whether it
    /// appeared, not what was chosen — which is why `recordAsked` is called
    /// regardless. See `ReviewPrompt.recordAsked`.
    @Environment(\.requestReview) private var requestReview
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PlaybackController.self) private var player

    func body(content: Content) -> some View {
        content.task(id: scenePhase) { await askIfEarned() }
    }

    /// How long after the app settles before asking.
    ///
    /// Long enough that the prompt is not competing with a resume, a splash
    /// dissolve or a tab restoring itself, all of which happen in the first
    /// second; short enough that it still belongs to the same moment of
    /// opening the app rather than arriving out of nowhere.
    private static let settle = Duration.seconds(4)

    private func askIfEarned() async {
        guard scenePhase == .active, isReady else { return }
        #if DEBUG
        // Never under a UI test (`-quietcastMuted`, which every one passes):
        // a freshly installed scratch simulator earns the prompt part way
        // through a tour, and it would come up over whatever the test was
        // about to tap. Added on 2026-11-15 as the cause of a failure that
        // turned out to be the launch splash (`QuietCastRobot.waitForSplash`);
        // kept, because the reasoning holds whether or not it has bitten.
        guard !ProcessInfo.processInfo.arguments.contains("-quietcastMuted") else { return }
        #endif
        // Cheap check first, so the overwhelmingly common answer — no — costs
        // nothing and never starts a timer.
        guard prompt.isDue(isPlaying: player.isPlaying) else { return }

        try? await Task.sleep(for: Self.settle)

        // **Asked again after the wait, and this is the point of the wait.**
        // Four seconds is plenty of time for the listener to have pressed play
        // — which is exactly the state the rule refuses — or to have sent the
        // app to the background. The shape state-of-the-app.md §3.28 is about:
        // a condition checked before a suspension says nothing about after it.
        guard !Task.isCancelled, scenePhase == .active, isReady,
              prompt.isDue(isPlaying: player.isPlaying)
        else { return }

        prompt.recordAsked()
        requestReview()
    }
}
