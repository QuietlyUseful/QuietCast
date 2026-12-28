import SwiftUI
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// Renders the marquee's moving part at points across its cycle and looks at
/// the pixels.
///
/// Reported as "when scrolling there is a moment where nothing gets displayed".
/// A marquee's phase lives in `@State` driven by `withAnimation`, which no
/// renderer can step, so the only way to see the frame being complained about
/// is to render the layout at a chosen offset — which is what
/// `QuietMarquee.MarqueeTrack` exists for.
@MainActor
struct MarqueeSnapshotTests {

    private static let width: CGFloat = 190
    private static let height: CGFloat = 24
    private static let spacing: CGFloat = 44
    private static let font: Font = .subheadline.weight(.semibold)
    private static let title = "Harry Potter and the Philosopher's Stone"

    /// Every offset the animation actually passes through, sampled finely
    /// enough that a blank lasting a fraction of a second cannot hide between
    /// two samples.
    @Test("Something is on screen at every point in the scroll")
    func neverGoesBlank() throws {
        let textWidth = Self.measuredWidth(of: Self.title)
        let distance = textWidth + Self.spacing

        var blankOffsets: [CGFloat] = []
        var samples = 0
        var offset: CGFloat = 0
        while offset >= -distance {
            samples += 1
            let image = try Self.render(offset: offset)
            if !Self.hasInk(image) { blankOffsets.append(offset) }
            offset -= 2
        }

        #expect(samples > 50, "the sweep has to be fine enough to catch a brief gap")
        #expect(
            blankOffsets.isEmpty,
            """
            \(blankOffsets.count) of \(samples) frames drew nothing at all \
            (text \(Int(textWidth))pt, container \(Int(Self.width))pt, \
            gap \(Int(Self.spacing))pt). First blank at offset \
            \(blankOffsets.first.map { Int($0) } ?? 0).
            """
        )
    }

    /// The loop point. At the end of the scroll the second copy is supposed to
    /// be exactly where the first began, so resetting the offset to zero is
    /// invisible. If the distance scrolled and the width actually drawn
    /// disagree, the title jumps at every loop — sideways by however much they
    /// differ, which for a long title is most of the window.
    @Test("The end of the cycle is pixel-identical to the start")
    func loopIsSeamless() throws {
        let textWidth = Self.measuredWidth(of: Self.title)
        let distance = textWidth + Self.spacing
        let start = try Self.render(offset: 0)

        // The seamless offset is *found* by rendering rather than assumed,
        // because this test's own width measurement rounds to a whole pixel
        // and the app's does not. Asserting against a computed offset made
        // half a point of rounding look like a fault — 12% of pixels differ
        // from a sub-pixel shift, because every glyph edge is anti-aliased.
        // The real invariant is that a seamless point exists and the animation
        // lands on it, which neither measurement's rounding can fake.
        var best = (offset: CGFloat(0), difference: Double(1))
        var probe = -distance - 30
        while probe <= -distance + 30 {
            // Drawn as the app draws the end of a cycle: the distance it
            // travels is the cycle it tells the edge fade about, so the
            // leading edge is whole again where the loop closes. Without
            // that the first letter was faded at the end and whole at the
            // start, and this test said so (2026-12-27).
            let difference = try Self.differingPixelFraction(start, Self.render(offset: probe, cycle: -probe))
            if difference < best.difference { best = (probe, difference) }
            probe += 0.5
        }

        #expect(
            best.difference < 0.01,
            "no offset in the cycle puts the second copy where the first began"
        )
        #expect(
            abs(distance + best.offset) <= 1,
            """
            the reset to zero is visible: the scroll travels \(distance)pt but \
            a seamless loop needs \(-best.offset)pt.
            """
        )
    }

    // MARK: - A phase from another cycle

    /// The blank the mini player actually showed.
    ///
    /// `offset` is `@State` and survives a new `text`, because SwiftUI reuses
    /// the view; `.task(id:)` resets it only *after* the render that changed
    /// the text. So the new title gets a frame at the old title's phase, and
    /// when the old title was long and near the end of its scroll while the new
    /// one is short, the whole of the new one sits off the leading edge —
    /// nothing is drawn at all. Reported as "I still got the blank name for the
    /// title but then it came up as normal".
    ///
    /// The offsets here are the real ones: what a 39-character title leaves
    /// behind, applied to a title a third of its length.
    @Test("A phase left over from a longer title is never drawn")
    func staleLongPhaseIsNotDrawn() throws {
        let shortTitle = "Hallowe'en"
        let longDistance = Self.measuredWidth(of: Self.title) + Self.spacing
        let shortDistance = Self.measuredWidth(of: shortTitle) + Self.spacing

        // Unguarded, that phase draws nothing: this is the bug, stated.
        let unguarded = try Self.render(text: shortTitle, offset: -longDistance)
        #expect(!Self.hasInk(unguarded), "the sweep below is only meaningful if this is the failure")

        // Guarded, the phase is refused because it belongs to another cycle.
        let phase = QuietMarquee.phase(
            offset: -longDistance,
            owner: "the long title's cycle",
            current: "this title's cycle",
            distance: shortDistance
        )
        #expect(phase == 0)
        #expect(Self.hasInk(try Self.render(text: shortTitle, offset: phase)))
    }

    /// The same guard as a pure property: nothing outside one cycle survives,
    /// and everything inside it is left alone.
    @Test("The phase guard clamps to one cycle and refuses another's")
    func phaseGuard() {
        let distance: CGFloat = 300

        // A phase from a cycle that is no longer on screen is not drawn at all.
        #expect(QuietMarquee.phase(offset: -280, owner: "a", current: "b", distance: distance) == 0)

        // Its own cycle's phases pass through untouched.
        #expect(QuietMarquee.phase(offset: 0, owner: "a", current: "a", distance: distance) == 0)
        #expect(QuietMarquee.phase(offset: -150, owner: "a", current: "a", distance: distance) == -150)
        #expect(QuietMarquee.phase(offset: -300, owner: "a", current: "a", distance: distance) == -300)

        // An animation still running from a cancelled cycle keeps driving the
        // offset — task cancellation does not stop it — so past the end of the
        // cycle is a state that really occurs, and there is nothing out there
        // to draw.
        #expect(QuietMarquee.phase(offset: -900, owner: "a", current: "a", distance: distance) == -300)
        #expect(QuietMarquee.phase(offset: 40, owner: "a", current: "a", distance: distance) == 0)

        // Before anything has been measured there is no cycle to be in.
        #expect(QuietMarquee.phase(offset: -50, owner: "a", current: "a", distance: 0) == 0)
    }

    /// The same sweep, written out as images to look at. Not an assertion:
    /// §3.46 — the probe in a pixel test fails silently in the exact shape of
    /// the bug it is looking for, so the images are what settle an argument
    /// about what is actually being drawn.
    @Test("Writes the cycle out for a human to look at")
    func writesTheCycle() throws {
        let textWidth = Self.measuredWidth(of: Self.title)
        let distance = textWidth + Self.spacing
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quietcast-marquee-cycle")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for step in 0...12 {
            let offset = -distance * CGFloat(step) / 12
            guard let data = try Self.render(offset: offset).pngData() else { continue }
            try? data.write(to: directory.appendingPathComponent("phase-\(step).png"))
        }

        #expect(FileManager.default.fileExists(atPath: directory.path))
    }

    /// The rule, as numbers. That the fade is drawn from the phase on each
    /// frame and not blended towards the end of the scroll is a thing only
    /// the app's own picture shows (`EdgeFade`): a render at a chosen offset
    /// is not animated, so it passed while the edge on the phone was square.
    @Test("A title is whole at rest and where the loop closes, and fades at the edge in between")
    func leadingFadeFollowsThePhase() {
        let width = QuietMarquee.MarqueeTrack.fadeWidth
        let cycle: CGFloat = 300
        let fade = { (offset: CGFloat) in QuietMarquee.MarqueeTrack.leadingFade(offset: offset, cycle: cycle) }

        #expect(fade(0) == 0)
        #expect(fade(-width / 2) == 0.5)
        #expect(fade(-width) == 1)
        #expect(fade(-cycle / 2) == 1)
        // The second copy's first letter is arriving where the first began.
        #expect(fade(-cycle + width / 2) == 0.5)
        #expect(fade(-cycle) == 0)
        // Never outside none-to-all, whatever a late animation hands it.
        #expect(fade(40) == 0)
        #expect(QuietMarquee.MarqueeTrack.leadingFade(offset: -1_000) == 1)
    }

    // MARK: - Rendering

    private static func render(text: String = title, offset: CGFloat, cycle: CGFloat? = nil) throws -> UIImage {
        let track = QuietMarquee.MarqueeTrack(
            text: text,
            font: font,
            colour: .white,
            spacing: spacing,
            offset: offset,
            maxWidth: width,
            cycle: cycle
        )
        .frame(width: width, height: height, alignment: .leading)
        .background(Color.black)

        let renderer = ImageRenderer(content: track)
        renderer.scale = 2
        return try #require(renderer.uiImage)
    }

    /// What the marquee itself measures, so the sweep covers the same distance
    /// the animation does rather than a guess at it.
    private static func measuredWidth(of text: String) -> CGFloat {
        let renderer = ImageRenderer(
            content: Text(text).font(font).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        )
        return renderer.uiImage?.size.width ?? 0
    }

    /// How much of two renders disagree, as a fraction of their pixels.
    private static func differingPixelFraction(_ a: UIImage, _ b: UIImage) -> Double {
        guard let left = grey(a), let right = grey(b), left.count == right.count, !left.isEmpty else {
            return 1
        }
        let differing = zip(left, right).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 40 ? 1 : 0) }
        return Double(differing) / Double(left.count)
    }

    private static func grey(_ image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height)
        let ok: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buffer : nil
    }

    /// Whether anything at all was drawn over the black ground.
    ///
    /// Deliberately the whole image and a low threshold: the claim under test
    /// is "nothing is displayed", so a single legible pixel anywhere disproves
    /// it, and a band guessed rather than measured is how §3.46's probe lied.
    private static func hasInk(_ image: UIImage) -> Bool {
        guard let cgImage = image.cgImage else { return false }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return false }

        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        // The context has to outlive the initializer that was handed the
        // pointer — §3.46 again, where a `CGContext(data: &buffer, …)` kept a
        // pointer that died on return and every read came back empty, which is
        // indistinguishable from the blank being looked for.
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = raw.bindMemory(to: UInt8.self)
            for pixel in stride(from: 0, to: width * height * 4, by: 4) {
                if bytes[pixel] > 40 || bytes[pixel + 1] > 40 || bytes[pixel + 2] > 40 {
                    return true
                }
            }
            return false
        }
        return drawn
    }
}
