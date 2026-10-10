import SwiftUI
import Testing
@testable import QuietCast

/// The album grid is two columns on a phone, and there is one of it.
///
/// Design-system §8.7 settled two columns on 2026-08-10, because at three nine
/// of twelve visible album titles truncated. `QuietMetrics.Artwork.gridMinimum`
/// was set to force it, and the Library grid and the collection grid went on
/// hard-coding `adaptive(minimum: 108)` beside it, so an iPhone 17 drew three
/// columns with every title cut short (forensic audit V3). The constant was
/// right and nothing read it: the pattern state-of-the-app §6 names.
@MainActor
struct CoverGridTests {

    /// Cell colours in reading order, so which colour sits where says how many
    /// columns the grid chose.
    private static let colours: [Color] = [.red, .green, .blue, .yellow, .purple, .orange]

    private func render(width: CGFloat) throws -> CGImage {
        let grid = QuietCoverGrid {
            ForEach(Array(Self.colours.enumerated()), id: \.offset) { _, colour in
                colour.aspectRatio(1, contentMode: .fit)
            }
        }
        .padding(QuietMetrics.screenInset)
        .frame(width: width)
        .background(Color.white)

        let renderer = ImageRenderer(content: grid)
        renderer.scale = 2
        let image = try #require(renderer.uiImage)
        if let data = image.pngData() {
            try? data.write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("covergrid_\(Int(width)).png")
            )
        }
        return try #require(image.cgImage)
    }

    /// Every iPhone width iOS 26 runs on, narrowest to widest.
    @Test("The cover grid is two columns on every phone width", arguments: [375.0, 393.0, 402.0, 420.0, 440.0])
    func twoColumnsOnAPhone(width: CGFloat) throws {
        let image = try render(width: width)
        // Three quarters of the way across the first row. With two columns that
        // is inside the second cell, green; with three it is inside the third,
        // blue. The first row's centre is found from the width alone, because
        // cells are square.
        let inset = QuietMetrics.screenInset
        let columnWidth = (width - 2 * inset - QuietMetrics.Artwork.gridSpacing) / 2
        let probe = CGPoint(x: width * 0.75, y: inset + columnWidth / 2)
        let colour = try #require(Self.colour(in: image, at: probe, pointWidth: width))
        #expect(colour == .green, "Expected the second cell of two at \(Int(width))pt, found \(colour)")
    }

    @Test("No feature view hard-codes its own grid minimum")
    func noHandWrittenGridMinimum() throws {
        // A render of the component cannot see a view that does not use it, and
        // not using it was the whole fault. So this reads the source: every
        // adaptive grid of covers goes through `QuietCoverGrid`.
        let features = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "QuietCast/Features")
        let files = try #require(FileManager.default.enumerator(at: features, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains("adaptive(minimum:") {
                offenders.append(file.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "Hard-coded grid minimum in \(offenders)")
    }

    // MARK: - Pixels

    private enum Probe: Equatable, CustomStringConvertible {
        case red, green, blue, yellow, other(Int, Int, Int)
        var description: String {
            switch self {
            case .red: "red"
            case .green: "green"
            case .blue: "blue"
            case .yellow: "yellow"
            case let .other(r, g, b): "rgb(\(r), \(g), \(b))"
            }
        }
    }

    /// The colour at a point given in the view's own points. Drawn into a buffer
    /// whose layout is stated here, inside the closure that owns it, for the two
    /// reasons `TrackRowSnapshotTests.hasNonBackgroundPixel` records.
    private static func colour(in image: CGImage, at point: CGPoint, pointWidth: CGFloat) -> Probe? {
        let width = image.width
        let height = image.height
        let scale = CGFloat(width) / pointWidth
        let x = Int(point.x * scale)
        // Core Graphics draws with the origin at the bottom.
        let y = height - 1 - Int(point.y * scale)
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        return buffer.withUnsafeMutableBytes { raw -> Probe? in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = raw.bindMemory(to: UInt8.self)
            // Row `y` counted from the bottom of the drawing is row
            // `height - 1 - y` in the buffer, which is stored top first.
            let offset = (height - 1 - y) * bytesPerRow + x * 4
            let r = Int(bytes[offset]), g = Int(bytes[offset + 1]), b = Int(bytes[offset + 2])
            switch (r > 180, g > 140, b > 180) {
            case (true, false, false): return .red
            case (false, true, false): return .green
            case (false, false, true): return .blue
            case (true, true, false): return .yellow
            default: return .other(r, g, b)
            }
        }
    }
}
