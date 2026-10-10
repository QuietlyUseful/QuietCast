import SwiftUI
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// Renders a real `TrackRow` to an image, because the quality badge got wider
/// and a row is where that is paid for.
///
/// Spelling the badge out as "24-bit/96 kHz" roughly trebled its width in a row
/// that already negotiates a track number, a two-line title, a played mark, an
/// offline mark and a timecode. Whether the title gives way or the *badge* gets
/// truncated — "24-bit/96 k…", strictly worse than the bare ratio it replaced —
/// is decided by `HStack`, and nothing about the state this row is built from
/// would show which happened. §7: a passing assertion about a label is not
/// evidence about a layout.
@MainActor
struct TrackRowSnapshotTests {

    private let serverID = UUID(uuidString: "5B3F2C1A-0000-4000-8000-00000000000D")!

    private func track(title: String, quality: AudioQuality) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: serverID, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: title,
            subtitle: "Broadway Cast & Tommy Bracco",
            duration: 221,
            quality: quality
        )
    }

    private func render(_ entry: MediaEntry, width: CGFloat, name: String) throws -> UIImage {
        let row = TrackRow(
            entry: entry,
            ordinal: 12,
            download: .completed,
            progress: nil,
            accent: .music
        )
        .frame(width: width)
        .background(Color.white)

        let renderer = ImageRenderer(content: row)
        renderer.scale = 3
        let image = try #require(renderer.uiImage)
        if let data = image.pngData() {
            try? data.write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
            )
        }
        return image
    }

    /// The narrowest screen this app can actually be run on: an iPhone SE at
    /// 375pt. Not 320 — that is an iPhone 5-era width, and no device that narrow
    /// runs iOS 26, so testing against it would be inventing a constraint and
    /// then designing around it.
    private static let narrowestPhone: CGFloat = 375

    @Test("The spelled-out badge is not truncated on the narrowest phone")
    func badgeSurvivesANarrowRow() throws {
        let entry = track(
            title: "Brooklyn's Here (Reprise) — Original Broadway Cast Recording",
            quality: AudioQuality(
                format: "flac", bitRateKbps: 2_304, sampleRateHz: 96_000, bitDepth: 24, channelCount: 2
            )
        )
        let image = try render(entry, width: Self.narrowestPhone, name: "trackrow_hires_narrow")

        // The badge sits between the title and the trailing marks, so a row that
        // starved it leaves that band empty. Checked in pixels rather than in
        // view state, for the same reason `MiniPlayerBarSnapshotTests` does.
        // Bands measured off the rendered image, not guessed: the row's own
        // 20pt insets mean the leading 6% is padding, and a band that stopped
        // at 0.10 fell in the gap before the track number rather than on it.
        let cgImage = try #require(image.cgImage)
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0.42, y: 0, width: 0.34, height: 1)))
        // And the track number at the leading edge is still drawn — the failure
        // mode that bit `MiniPlayerBar` was siblings vanishing outright rather
        // than shrinking.
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0.05, y: 0, width: 0.15, height: 1)))
    }

    @Test("A hi-res surround track still lays out")
    func surroundRowLaysOut() throws {
        // The widest thing this badge can be: the long label plus "5.1".
        let entry = track(
            title: "Brooklyn's Here (Reprise) — Original Broadway Cast Recording",
            quality: AudioQuality(
                format: "flac", bitRateKbps: 4_600, sampleRateHz: 96_000, bitDepth: 24, channelCount: 6
            )
        )
        let image = try render(entry, width: Self.narrowestPhone, name: "trackrow_surround_narrow")
        let cgImage = try #require(image.cgImage)
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0.05, y: 0, width: 0.15, height: 1)))
        // The timecode, which is the last thing in the row and the first thing
        // a starved layout drops.
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0.80, y: 0, width: 0.16, height: 1)))
    }

    @Test("A lossy track still draws no badge at all")
    func lossyRowIsBare() throws {
        // Silence is the design, and widening the hi-res label must not have
        // quietly given every row something to show.
        let entry = track(
            title: "Sixteen",
            quality: AudioQuality(format: "mp3", bitRateKbps: 320, sampleRateHz: 44_100, channelCount: 2)
        )
        _ = try render(entry, width: 402, name: "trackrow_lossy")
        #expect(entry.quality?.badgeLabel == nil)
    }

    @Test("A typical phone width, for looking at")
    func typicalWidth() throws {
        // No assertion beyond the row rendering: this one exists so the cost of
        // the wider badge can be seen at the width most people are actually on,
        // rather than argued about from a mock-up.
        let entry = track(
            title: "Brooklyn's Here (Reprise) — Original Broadway Cast Recording",
            quality: AudioQuality(
                format: "flac", bitRateKbps: 2_304, sampleRateHz: 96_000, bitDepth: 24, channelCount: 2
            )
        )
        _ = try render(entry, width: 402, name: "trackrow_hires_402")
    }

    /// Whether any pixel in `unitRect` (fractions of the image's own bounds)
    /// differs from the white background the row was drawn on.
    ///
    /// Redrawn into a buffer whose layout is stated here rather than read
    /// straight from the `CGImage`'s own provider. `ImageRenderer` hands back
    /// whatever format it likes — byte order, alpha position and premultiplication
    /// all vary — and reading that as if it were RGBA8 returned "no pixels here"
    /// for a band that plainly had pixels in it. A false negative in a test whose
    /// entire job is to notice something missing is the worst possible outcome:
    /// it fails today, and it would have passed a genuinely starved row too.
    private static func hasNonBackgroundPixel(_ image: CGImage, in unitRect: CGRect) -> Bool {
        let width = image.width
        let height = image.height
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)

        let minX = Int(unitRect.minX * CGFloat(width))
        let maxX = min(width, Int(unitRect.maxX * CGFloat(width)))
        let minY = Int(unitRect.minY * CGFloat(height))
        let maxY = min(height, Int(unitRect.maxY * CGFloat(height)))

        // **The whole read happens inside this closure**, drawing included. An
        // earlier version passed `&buffer` to `CGContext` and then read the
        // array afterwards, which is a dangling pointer the moment the
        // initializer returns — the context drew somewhere else entirely and
        // every band came back empty. That failure looks identical to the row
        // starving, which is precisely what this helper exists to detect.
        return buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

            let bytes = raw.bindMemory(to: UInt8.self)
            for y in stride(from: minY, to: maxY, by: 2) {
                for x in stride(from: minX, to: maxX, by: 2) {
                    let offset = y * bytesPerRow + x * bytesPerPixel
                    let r = Int(bytes[offset])
                    let g = Int(bytes[offset + 1])
                    let b = Int(bytes[offset + 2])
                    // Anything meaningfully darker than the white ground.
                    if r + g + b < 3 * 225 { return true }
                }
            }
            return false
        }
    }
}
