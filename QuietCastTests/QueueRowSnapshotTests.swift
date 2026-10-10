import SwiftUI
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// The Queue sheet's Playing row draws a small cover, not a wide black box
/// with a small cover in the middle of it (forensic audit V1).
///
/// The dimming shape that marks the current row sat unframed in a `ZStack`
/// beside a framed cover, so it took whatever width the row offered and the
/// `ZStack` grew to match. Only a render shows that: nothing in the row's
/// state is wrong.
@MainActor
struct QueueRowSnapshotTests {

    private static let width: CGFloat = 402

    private func render(isCurrent: Bool, name: String) throws -> CGImage {
        let row = QueueRow(
            title: "Suddenly Seymour",
            subtitle: "Jonathan Groff",
            accent: QuietAccent(.music),
            isCurrent: isCurrent
        )
        .environment(ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        ))
        .frame(width: Self.width)
        .background(Color.white)

        let renderer = ImageRenderer(content: row)
        renderer.scale = 3
        let image = try #require(renderer.uiImage)
        if let data = image.pngData() {
            try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png"))
        }
        return try #require(image.cgImage)
    }

    @Test("The Playing row's dimming covers the cover and nothing beside it")
    func currentRowDimsOnlyTheCover() throws {
        let image = try render(isCurrent: true, name: "queuerow_current")
        // The cover is 40pt at the leading edge and the title starts after the
        // row's 12pt gap. That gap is ground in a correct row and black in the
        // broken one, so it is the band to read.
        let cover = QuietMetrics.Artwork.queueRow
        let gap = CGRect(
            x: (cover + 3) / Self.width, y: 0,
            width: (QuietMetrics.Spacing.row - 6) / Self.width, height: 1
        )
        #expect(!Self.hasDarkPixel(image, in: gap), "The dimming spills past the cover")
        // And the cover itself is still dimmed, so the row can still be found.
        #expect(Self.hasDarkPixel(image, in: CGRect(x: 0.01, y: 0, width: cover / Self.width - 0.02, height: 1)))
    }

    /// Whether any pixel in `unitRect` is clearly darker than the white ground.
    /// Black at 45% over white is mid grey (about 140), not black: the first
    /// version of this probe asked for near black, read the broken row's wide
    /// grey box as ground, and passed against the fault it was written for. Drawn into a buffer whose
    /// layout is stated here, inside the closure that owns it, for the reasons
    /// `TrackRowSnapshotTests.hasNonBackgroundPixel` records.
    private static func hasDarkPixel(_ image: CGImage, in unitRect: CGRect) -> Bool {
        let width = image.width, height = image.height, bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let minX = Int(unitRect.minX * CGFloat(width)), maxX = min(width, Int(unitRect.maxX * CGFloat(width)))
        let minY = Int(unitRect.minY * CGFloat(height)), maxY = min(height, Int(unitRect.maxY * CGFloat(height)))
        return buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = raw.bindMemory(to: UInt8.self)
            for y in stride(from: minY, to: maxY, by: 2) {
                for x in stride(from: minX, to: maxX, by: 2) {
                    let offset = y * bytesPerRow + x * 4
                    if Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2]) < 3 * 200 { return true }
                }
            }
            return false
        }
    }
}
