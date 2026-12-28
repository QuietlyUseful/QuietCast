import MediaPlayer
import Testing
import UIKit
@testable import QuietCast

/// The system's volume view puts its slider at the top of its bounds; in the
/// Output sheet's row the track sat above the glyphs beside it (the
/// developer's phone, 28 December 2026).
///
/// **These hold the arithmetic and the hook, not the picture.** The Simulator
/// gives `MPVolumeView` no slider and an empty rectangle at the origin
/// (measured: `(0, 0, 0, 0)` from the system's own view, which is what
/// `theHookCentres` fails on without the override). Whether the track is in
/// the middle of its row is seen on a device and nowhere else.
@Suite("The volume slider sits in the middle of its row")
@MainActor
struct VolumeSliderTests {
    private let row = CGRect(x: 0, y: 0, width: 300, height: 44)

    @Test("A slider laid out from the top is moved to the middle, and only moved")
    func movedNotResized() {
        let top = CGRect(x: 6, y: 0, width: 288, height: 18)
        let centred = CentredVolumeView.centred(top, in: row)
        #expect(centred.midY == row.midY)
        #expect(centred.minX == top.minX)
        #expect(centred.size == top.size)
    }

    @Test("One taller than its row is still centred on it")
    func tallerThanTheRow() {
        let tall = CGRect(x: 0, y: 0, width: 300, height: 60)
        #expect(CentredVolumeView.centred(tall, in: row).midY == row.midY)
    }

    @Test("One already in the middle stays where it is")
    func alreadyCentred() {
        let middle = CGRect(x: 0, y: 5, width: 300, height: 34)
        #expect(CentredVolumeView.centred(middle, in: row) == middle)
    }

    @Test("The view asks for its slider in the middle, whatever height it is given")
    func theHookCentres() {
        for height in [44.0, 60.0, 88.0] {
            let bounds = CGRect(x: 0, y: 0, width: 300, height: height)
            let view = CentredVolumeView(frame: bounds)
            let asked = view.volumeSliderRect(forBounds: bounds)
            #expect(abs(asked.midY - bounds.midY) < 0.5, "at \(height): \(asked)")
        }
    }

    @Test("After layout, any slider it holds is in the middle")
    func laidOut() {
        let view = CentredVolumeView(frame: row)
        view.showsVolumeSlider = true
        view.setNeedsLayout()
        view.layoutIfNeeded()
        for case let slider as UISlider in view.subviews {
            #expect(abs(slider.frame.midY - row.midY) < 0.5, "\(slider.frame)")
        }
    }
}
