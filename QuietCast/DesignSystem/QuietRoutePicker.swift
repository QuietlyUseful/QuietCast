import AVKit
import SwiftUI

/// The output picker — AirPlay, Bluetooth, whatever the phone can reach.
///
/// The app had none. Not in either player, not in the mini player, not in a
/// menu: there was no way to move audio to a speaker from inside QuietCast at
/// all, and the only route out was Control Centre. Apple Music, Spotify and
/// Amazon Music all put this one tap from the now-playing screen, and a
/// self-hosted client whose whole premise is "your media, in your house" is
/// precisely the app someone wants to push at a HomePod.
///
/// `AVRoutePickerView` rather than a hand-rolled sheet: it is the only way to
/// get the system's own device list, it updates itself as devices appear, and
/// it renders the animated glyph that tells you something is already routed
/// elsewhere. There is no SwiftUI equivalent.
struct QuietRoutePicker: UIViewRepresentable {
    var tint: Color

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        // The system glyph only; the surrounding control supplies the hit
        // target, so the view itself must not add chrome of its own.
        view.prioritizesVideoDevices = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {
        view.tintColor = UIColor(tint)
        view.activeTintColor = UIColor(tint)
    }
}

extension QuietRoutePicker {
    /// Sized and labelled to sit in a player's secondary control row.
    ///
    /// The hit target is the project's 44pt floor rather than the glyph's own
    /// size, and the accessibility label is supplied here because
    /// `AVRoutePickerView` announces itself only as "AirPlay" — true, but it
    /// does not say what happens, and on a phone with a Bluetooth speaker
    /// paired the sheet it opens is not only about AirPlay.
    static func control(tint: Color) -> some View {
        QuietRoutePicker(tint: tint)
            .frame(width: QuietGlass.minimumHitTarget, height: QuietGlass.minimumHitTarget)
            .accessibilityLabel("Output device")
            .accessibilityHint("Choose where this plays.")
    }
}
