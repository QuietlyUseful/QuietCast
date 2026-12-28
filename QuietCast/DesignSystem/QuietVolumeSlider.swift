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

    func makeUIView(context: Context) -> CentredVolumeView {
        let view = CentredVolumeView(frame: .zero)
        view.showsVolumeSlider = true
        applyTint(to: view)
        return view
    }

    func updateUIView(_ view: CentredVolumeView, context: Context) {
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

/// `MPVolumeView` with its slider in the middle of the height it is given.
///
/// Left alone it lays the slider out from the top of its bounds. In a row
/// 44 points high the track sat 13 points above the two glyphs beside it and
/// the thumb reached out of the top of the row: seen on the developer's phone
/// in the Output sheet on 28 December 2026, where a card behind the row made
/// it plain. It had been as far out under the players' transport since
/// September, with nothing behind it to show it. **The Simulator draws no
/// slider**, so no tour could have photographed this; only a device shows it.
final class CentredVolumeView: MPVolumeView {
    /// The documented place to say where the slider goes.
    override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
        Self.centred(super.volumeSliderRect(forBounds: bounds), in: bounds)
    }

    /// And whatever placed it: this holds if a system version stops asking
    /// the method above.
    override func layoutSubviews() {
        super.layoutSubviews()
        for case let slider as UISlider in subviews {
            let wanted = Self.centred(slider.frame, in: bounds)
            if abs(slider.frame.minY - wanted.minY) > 0.5 { slider.frame = wanted }
        }
    }

    /// The same rectangle, moved up or down until its middle is the middle
    /// of `bounds`. Its width, height and horizontal place are the system's.
    static func centred(_ rect: CGRect, in bounds: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: bounds.midY - rect.height / 2, width: rect.width, height: rect.height)
    }
}
