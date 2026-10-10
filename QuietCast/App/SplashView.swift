import QuietCastCore
import SwiftUI

/// The launch screen, continued.
///
/// iOS draws a static screen from `UILaunchScreen` in `Info.plist` before a
/// line of this app's code runs, and it cannot be animated, contain a view, or
/// know anything. All it can do is fill the screen with `LaunchBackground`.
/// This view's whole job is to pick that up without a seam: it paints the *same*
/// colour, so the only thing that changes at the handoff is the mark fading in.
/// Anyone watching sees one screen, not two.
///
/// It also covers something real. Behind it, `AppServices.bootstrap()` is
/// reading credentials out of the Keychain and reconnecting saved servers, and
/// Home is a grid of skeletons until that lands. Waiting a beat means a warm
/// launch arrives at content rather than at placeholders — and `SplashGate`
/// makes sure the wait is bounded when the server is off.
struct SplashView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Drives the entrance. Starts down and faded so there is something to
    /// animate *from*; the launch screen it replaces has no mark at all, so a
    /// mark that simply appeared would be a pop.
    @State private var hasAppeared = false

    var body: some View {
        ZStack {
            // The same token `LaunchBackground` was built from. If these two
            // ever drift, the seam shows up as a flash of the wrong grey at
            // launch — which is exactly what an empty `UIColorName` was doing.
            QuietColours.background
                .ignoresSafeArea()

            // The glyph, not the app-icon tile.
            //
            // Drawing the icon as shipped put a dark navy rounded rect on a
            // near-black ground: on dark it was a faint square you could barely
            // make out, and on light it would have been a heavy dark block. The
            // asset is the mark cut out of the tile and rendered as a template,
            // so it takes the app's accent — which has a value for each
            // appearance and for Increase Contrast, and therefore reads on every
            // ground the app has.
            Image("LaunchLogo")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(QuietColours.accent)
                .frame(width: 132, height: 132)
                .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.88)
                .opacity(hasAppeared ? 1 : 0)
        }
        // One element, and it is not a control. Without this VoiceOver finds an
        // unlabelled image on a screen with nothing else on it, and announces
        // nothing at all for as long as the splash is up.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("QuietCast")
        .onAppear {
            // Reduce Motion takes the scale, not the fade. A cross-fade is not
            // the motion the setting is about, and removing it as well would
            // leave the mark snapping in — more jarring than what it replaced,
            // which is the usual way this setting gets handled badly.
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.82)) {
                hasAppeared = true
            }
        }
    }
}

/// Holds the splash over the app until the launch work behind it is done.
///
/// A modifier rather than something `RootView` does inline, because the rule it
/// enforces — cover the launch, never delay the listener — is easier to keep
/// true in one place than spread across a view that already handles onboarding,
/// routing and scene phase.
struct QuietSplash: ViewModifier {
    let isReady: Bool

    @State private var isShowing = true
    /// Monotonic on purpose. A wall clock can step — NTP settles seconds after
    /// a cold boot, which is exactly when an app is being launched — and a
    /// backwards step would make the splash look as though it had only just
    /// appeared, restarting the wait.
    @State private var shownAt = ContinuousClock.now
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay {
                if isShowing {
                    SplashView()
                        // Fades out over the app rather than the app fading in
                        // under it: the content behind is already laid out and
                        // final, so there is nothing to animate on that side.
                        .transition(.opacity)
                        // While it is up it is the screen. Without this,
                        // VoiceOver and any stray tap reach the tab bar
                        // underneath a view that is covering it.
                        .accessibilityAddTraits(.isModal)
                }
            }
            // Keyed on `isReady`, so the moment bootstrap lands this is torn
            // down and asked again with the answer it was waiting for. That is
            // what turns one rule into both behaviours: while the work is
            // outstanding the wait runs to the ceiling, and the instant it
            // finishes the wait becomes whatever is left of the floor.
            .task(id: isReady) {
                let waiting = SplashGate.secondsRemaining(
                    shownFor: shownAt.secondsSince(),
                    workHasFinished: isReady
                )
                do {
                    try await Task.sleep(for: .seconds(waiting))
                } catch {
                    // Cancelled because `isReady` flipped. The replacement task
                    // is already computing the shorter wait — dismissing here
                    // would cut the floor short and put the flicker back.
                    return
                }
                guard isShowing else { return }
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .easeOut(duration: 0.35)) {
                    isShowing = false
                }
            }
    }
}

private extension ContinuousClock.Instant {
    /// Seconds elapsed since this instant.
    func secondsSince() -> TimeInterval {
        let elapsed = ContinuousClock.now - self
        return TimeInterval(elapsed.components.seconds)
            + TimeInterval(elapsed.components.attoseconds) / 1e18
    }
}

extension View {
    /// - Parameter isReady: Whether the work the splash is covering has
    ///   finished. Pass `true` when there is none — a first launch has no
    ///   servers to connect, and holding the logo up while nothing happens is
    ///   the delay everybody hates splash screens for.
    func quietSplash(isReady: Bool) -> some View {
        modifier(QuietSplash(isReady: isReady))
    }
}
