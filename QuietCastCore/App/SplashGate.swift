import Foundation

/// How long the splash screen is allowed to stay on screen.
///
/// This is here rather than in the view because it is a decision, and the
/// decision is the only part of a splash screen that can be wrong. The drawing
/// is trivial; the timing is where splash screens turn into the thing everyone
/// complains about — an app that makes you look at a logo for two seconds
/// before it will let you do anything.
///
/// Two bounds, and they answer different failures.
///
/// **The floor** exists because the work behind the splash is usually fast. On
/// a warm launch with a server on the same Wi-Fi, `bootstrap()` can finish in
/// well under a tenth of a second, and a splash dismissed that quickly is not a
/// splash — it is a flicker, which reads as a bug rather than as branding.
///
/// **The ceiling** exists because `bootstrap()` ends in `servers.connectAll()`,
/// which is network work. A server that is switched off does not fail fast; it
/// fails at the URLSession timeout, which is tens of seconds. Waiting for it
/// would hold a fully usable app behind a logo for half a minute — and the app
/// behind has a perfectly good answer for that case already, which is the
/// failure banner on Home. So the splash gives up long before the network does.
///
/// The splash therefore never *adds* more than `maximumOnScreen`, and the work
/// it was waiting for keeps running after it goes.
public enum SplashGate {

    /// Below this, the dismissal reads as a flicker instead of a transition.
    public static let minimumOnScreen: TimeInterval = 0.45

    /// Above this, the splash is costing the listener time rather than saving
    /// them a flash of empty content.
    public static let maximumOnScreen: TimeInterval = 1.8

    /// How much longer the splash must stay up.
    ///
    /// - Parameters:
    ///   - elapsed: How long it has already been on screen.
    ///   - workHasFinished: Whether the launch work behind it is done. This is
    ///     also `true` when there is no work to wait for — a first launch has no
    ///     servers to connect, so there is nothing for the splash to cover.
    /// - Returns: Seconds to wait before dismissing. Never negative, so a caller
    ///   can pass it straight to `Task.sleep`.
    public static func secondsRemaining(
        shownFor elapsed: TimeInterval,
        workHasFinished: Bool
    ) -> TimeInterval {
        // A launch slow enough to pass the ceiling has already served the floor,
        // because the floor is the smaller of the two. Clamping at zero is what
        // keeps that true rather than merely likely.
        let target = workHasFinished ? minimumOnScreen : maximumOnScreen
        return max(0, target - elapsed)
    }
}
