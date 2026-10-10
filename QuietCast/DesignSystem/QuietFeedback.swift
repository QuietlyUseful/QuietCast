import SwiftUI

/// Touch feedback: the part of "premium" that is felt rather than seen.
///
/// Before this file the app had no haptics at all and no press response on any
/// card, tile or row — every tap was silent and visually inert, which is the
/// difference people describe as an app feeling "cheap" without being able to
/// point at a control. Apple Music, Spotify and Absorb all confirm a tap in at
/// least one non-visual channel.
///
/// Two rules, so this stays consistent rather than sprinkled:
///
/// - **Haptics mark a state change the user caused**, not every tap. Play/pause,
///   a filter changing what is on screen, a download finishing, something being
///   deleted. A tap that merely navigates gets none — the push animation is
///   already the confirmation.
/// - **Press feedback belongs to anything that looks tappable but is not a
///   system control.** System buttons already scale; `buttonStyle(.plain)` on a
///   card removes that, which is why every grid tile in this app was inert.
enum QuietHaptics {

    /// A control that toggled: play/pause, shuffle, keep, favourite.
    case toggle
    /// A selection that changed what is on screen: a filter chip, a library tab.
    case selection
    /// Something completed successfully: a download finished, a server connected.
    case success
    /// Something was refused or failed.
    case failure
    /// Something was destroyed: a download removed, a server forgotten.
    case removal

    #if canImport(UIKit)
    @MainActor
    func play() {
        switch self {
        case .toggle:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .selection:
            UISelectionFeedbackGenerator().selectionChanged()
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .failure:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .removal:
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        }
    }
    #else
    @MainActor
    func play() {}
    #endif
}

/// A button style for content that is tappable but draws itself — grid tiles,
/// shelf cards, track rows.
///
/// `buttonStyle(.plain)` was used everywhere to stop SwiftUI tinting artwork
/// blue, but it also removes the press response, leaving covers that do not
/// acknowledge a touch at all. This keeps the plain rendering and puts the
/// response back.
///
/// The scale is deliberately small. A cover is a large object; the 0.96 that
/// reads well on a toolbar button looks like a bounce at 138pt.
struct QuietPressStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    var dims: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed && dims ? 0.82 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == QuietPressStyle {
    /// Plain rendering plus a press response. The default for content cells.
    static var quietPress: QuietPressStyle { QuietPressStyle() }

    /// For rows, where scaling the whole width reads as the list wobbling.
    static var quietPressRow: QuietPressStyle { QuietPressStyle(scale: 0.99, dims: true) }
}

extension View {
    /// Fires a haptic when `value` changes, skipping the initial render.
    func quietHaptic<V: Equatable>(_ haptic: QuietHaptics, on value: V) -> some View {
        modifier(QuietHapticModifier(haptic: haptic, value: value))
    }
}

private struct QuietHapticModifier<V: Equatable>: ViewModifier {
    let haptic: QuietHaptics
    let value: V

    func body(content: Content) -> some View {
        content.onChange(of: value) { _, _ in
            haptic.play()
        }
    }
}
