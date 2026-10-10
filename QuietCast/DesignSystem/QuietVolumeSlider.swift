import MediaPlayer
import SwiftUI

/// The system volume, as a slider under a player's transport.
///
/// Backed by `MPVolumeView`, the only supported way for an app to show and set
/// the device volume: it moves with the hardware buttons, follows the output
/// route (AirPods, a speaker, CarPlay), and needs no permission. Apple Music
/// and Spotify both carry one; state-of-the-app §5.3 listed it as not done
/// until 2026-09-27, when the developer asked for it.
///
/// The Simulator has no volume to show, so this draws an empty track there.
/// Only a device shows it working.
struct QuietVolumeSlider: View {
    let tint: Color

    var body: some View {
        HStack(spacing: QuietMetrics.Spacing.row) {
            Image(systemName: "speaker.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityHidden(true)
            SystemVolumeView(tint: UIColor(tint))
                .frame(height: QuietGlass.minimumHitTarget)
            Image(systemName: "speaker.wave.3.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityHidden(true)
        }
    }
}

/// `MPVolumeView` itself, with its route button off: the player already has
/// the AirPlay control (`QuietRoutePicker`), and two ways to pick an output
/// side by side is one too many.
private struct SystemVolumeView: UIViewRepresentable {
    let tint: UIColor

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsVolumeSlider = true
        applyTint(to: view)
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        applyTint(to: view)
    }

    /// `MPVolumeView` exposes no tint of its own; its slider is a plain
    /// `UISlider` inside it.
    private func applyTint(to view: MPVolumeView) {
        for case let slider as UISlider in view.subviews {
            slider.minimumTrackTintColor = tint
        }
    }
}
