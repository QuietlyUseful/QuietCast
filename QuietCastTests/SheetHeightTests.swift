import CoreGraphics
import Testing
@testable import QuietCast

/// A sheet sized from its own safe-area insets asked for a height that
/// changed those insets, and the system reported the presentation "rapidly
/// switching" (FI1, 28 December 2026). The rule that replaced it takes a
/// bar reading only when it can be one, and never lets it grow.
@Suite("A sheet that hugs its content cannot be moved by its own bar")
@MainActor
struct SheetHeightTests {

    @Test("Before anything is measured there is no height to ask for")
    func nothingMeasured() {
        #expect(QuietSheetHeight.detent(content: 0, bar: nil, windowBottom: 34) == nil)
        #expect(QuietSheetHeight.detent(content: -.infinity, bar: 56, windowBottom: 34) == nil)
        #expect(QuietSheetHeight.detent(content: .nan, bar: 56, windowBottom: 34) == nil)
    }

    @Test("Until a bar has been read, the usual bar stands in")
    func fallbackBar() {
        let height = QuietSheetHeight.detent(content: 300, bar: nil, windowBottom: 34)
        #expect(height == 300 + QuietSheetHeight.usualBar + 34)
    }

    @Test("The reading from before the bar exists is ignored")
    func zeroIsNotABar() {
        #expect(QuietSheetHeight.bar(accepting: 0, after: nil) == nil)
        #expect(QuietSheetHeight.bar(accepting: 0, after: 54) == 54)
    }

    @Test("A reading with the status bar in it is ignored")
    func inflatedIsNotABar() {
        let inflated = QuietSheetHeight.largestBar + 1
        #expect(QuietSheetHeight.bar(accepting: inflated, after: nil) == nil)
        #expect(QuietSheetHeight.bar(accepting: inflated, after: 54) == 54)
        #expect(QuietSheetHeight.bar(accepting: .infinity, after: 54) == 54)
        #expect(QuietSheetHeight.bar(accepting: .nan, after: 54) == 54)
    }

    @Test("A reading smaller than anything a finger could hit is ignored")
    func tinyIsNotABar() {
        #expect(QuietSheetHeight.bar(accepting: 12, after: nil) == nil)
        #expect(QuietSheetHeight.bar(accepting: 43.9, after: 54) == 54)
    }

    @Test("The smallest valid reading is the one kept")
    func smallestIsKept() {
        var kept: CGFloat?
        for reading in [0, 110, 56, 54, 0, 54] as [CGFloat] {
            kept = QuietSheetHeight.bar(accepting: reading, after: kept)
        }
        #expect(kept == 54)
    }

    /// The property the fault was missing: once a bar has been read, the
    /// height it produces never goes back up, whatever is read after it, so
    /// it cannot go back and forth. Before that the usual bar stands in, and
    /// the first reading may move the height once, either way.
    @Test("No run of readings can raise the height again")
    func neverRises() {
        var kept: CGFloat?
        var heights: [CGFloat] = []
        // Rising, falling and alternating, with the wrong ones mixed in: what
        // a sheet whose insets followed its own height would report.
        let readings: [CGFloat] = [0, 90, 56, 100, 54, 112, 0, 54, 96, 50, 111, 50, 1000, 44, 60]
        for reading in readings {
            kept = QuietSheetHeight.bar(accepting: reading, after: kept)
            guard kept != nil else { continue }
            if let height = QuietSheetHeight.detent(content: 320, bar: kept, windowBottom: 34) {
                heights.append(height)
            }
        }
        // Every reading but the first, which was the zero from before the bar.
        #expect(heights.count == readings.count - 1)
        for (earlier, later) in zip(heights, heights.dropFirst()) {
            #expect(later <= earlier)
        }
        #expect(kept == 44)
        // And it settles: far fewer heights than readings.
        #expect(Set(heights).count == 5)
    }

    @Test("The height follows the content, and only the content")
    func followsContent() {
        let without = QuietSheetHeight.detent(content: 320, bar: 54, windowBottom: 34)
        let withVolume = QuietSheetHeight.detent(content: 384, bar: 54, windowBottom: 34)
        #expect(without == 408)
        #expect(withVolume == 472)
        // A part of a point is asked for as the next whole one: a height
        // that differs by a fraction between two passes is two detents.
        #expect(QuietSheetHeight.detent(content: 320.2, bar: 54, windowBottom: 34) == 409)
    }

    @Test("A window with no home indicator adds nothing, and never takes away")
    func noIndicator() {
        #expect(QuietSheetHeight.detent(content: 300, bar: 54, windowBottom: 0) == 354)
        #expect(QuietSheetHeight.detent(content: 300, bar: 54, windowBottom: -8) == 354)
    }
}
