import SwiftUI
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// Renders `MiniPlayerBar` to a real image with no simulator content, no
/// server, and no downloaded audio involved — a long title is the only
/// thing that mattered for the bug this guards against, and it is
/// hand-built here rather than fetched from anywhere.
///
/// Written after a title long enough to scroll made `MiniPlayerBar`'s
/// cover and both transport buttons stop rendering entirely — not shrunk,
/// absent — while a short title's row looked fine, which is exactly the
/// kind of thing a snapshot catches and a plain state assertion cannot: the
/// bug was never in what `PlaybackController` reported, only in what
/// `HStack` chose to draw from it.
@MainActor
struct MiniPlayerBarSnapshotTests {
    private final class FakeSession: AudioSessionControlling {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class FakeNowPlaying: NowPlayingPresenting {
        func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        func clear() {}
    }

    /// §3.99: why it will not play, on both players, with the way out. The
    /// pictures are the point; the assertion is only that there is room for
    /// the words and a button under them.
    @Test("Both players say why something will not play")
    func rendersFailure() async throws {
        let controller = PlaybackController(session: FakeSession(), nowPlaying: FakeNowPlaying())
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk")
        let item = PlaybackItem(
            id: id, title: "The Long Corridor", subtitle: "A. Writer", duration: 3_600,
            timeline: .single(duration: 3_600, source: .remote(URL(string: "https://example.test/a.mp3")!))
        )
        let store = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        await controller.play(item)
        controller.pause()
        func height(_ name: String, _ view: some View) throws -> CGFloat {
            let renderer = ImageRenderer(content: view
                .environment(DownloadManager())
                .environment(store)
                .environment(controller)
                .frame(width: 375)
                .background(Color.white))
            renderer.scale = 2
            let image = try #require(renderer.uiImage)
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
            try? image.pngData()?.write(to: path)
            return image.size.height
        }
        controller.resolveItem = { _ in throw ServerError.credentialsRejected }
        await controller.play(entry: MediaEntry(id: id, role: .book, title: item.title))
        #expect(controller.signInNeeded == .audiobookshelf)
        _ = try height("mini-failed", MiniPlayerBar(controller: controller, openPlayer: {}).frame(height: 60))
        #expect(try height("line-failed", PlayerInfoLine(item: item)) > 44)
    }

    @Test("Mini player still lays out its cover and buttons for a title long enough to scroll")
    func rendersLongTitleWithoutLosingSiblings() async throws {
        let serverID = UUID()
        let controller = PlaybackController(session: FakeSession(), nowPlaying: FakeNowPlaying())
        let item = PlaybackItem(
            id: MediaID(serverID: serverID, kind: .podcast, remoteID: "ep-1", subID: "sub-1"),
            title: "282: 1st Day on Earth! Ft. Direct_Caterpillar77",
            subtitle: "Two Hot Takes",
            duration: 3_600,
            timeline: .single(duration: 3_600, source: .remote(URL(string: "https://example.test/a.mp3")!))
        )
        await controller.play(item)

        let bar = MiniPlayerBar(controller: controller, openPlayer: {})
            .environment(DownloadManager())
            .environment(ServerStore(
                credentials: InMemoryCredentialStore(),
                defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
            ))
            .frame(width: 402, height: 100)
            .background(Color.black)

        let renderer = ImageRenderer(content: bar)
        renderer.scale = 3
        let image = try #require(renderer.uiImage)

        // Saved for a human to look at, but the real assertions below don't
        // depend on anyone doing so.
        if let data = image.pngData() {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("miniplayer_snapshot.png")
            try? data.write(to: path)
        }

        // The cover sits against the leading edge and the buttons against
        // the trailing one — a starved layout draws neither, leaving both
        // regions pure background against nothing but the title in between.
        // Checked against pixels, not view state, because the bug was never
        // in what `PlaybackController` reported.
        let cgImage = try #require(image.cgImage)
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0, y: 0, width: 0.12, height: 1)))
        #expect(Self.hasNonBackgroundPixel(cgImage, in: CGRect(x: 0.85, y: 0, width: 0.15, height: 1)))
    }

    /// **iOS 27 gives the inline capsule less room than the title estimate
    /// allowed.** The bar sized its scrolling title from a guess at what was
    /// left beside the cover and buttons, made against iOS 26; on an iPhone 17
    /// running iOS 27 the capsule between the Home and Search buttons is about
    /// 222pt, the title overflowed, and the cover and the pause button were
    /// pushed half out of the capsule (device screenshot, 2026-09-26). Rendered
    /// at that width, on a white ground so the near-black title and glyphs
    /// show up.
    @Test("In a capsule as narrow as iOS 27's, the cover and the play button stay whole")
    func narrowCapsuleKeepsCoverAndButton() async throws {
        let controller = PlaybackController(session: FakeSession(), nowPlaying: FakeNowPlaying())
        var item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "t-1"),
            title: "You Will Be Found (feat. Ben Platt, Kristolyn Lloyd, Will Roland & Laura Dreyfuss)",
            subtitle: "Ben Platt, Kristolyn Lloyd, Will Roland, Laura Dreyfuss, Mike Faist, Rachel Bay Jones",
            duration: 300,
            timeline: .single(duration: 300, source: .remote(URL(string: "https://example.test/a.flac")!))
        )
        item.album = "Dear Evan Hansen (Original Broadway Cast Recording)"
        await controller.play(item)

        let width: CGFloat = 222
        let bar = MiniPlayerBar(controller: controller, openPlayer: {})
            .environment(DownloadManager())
            .environment(ServerStore(
                credentials: InMemoryCredentialStore(),
                defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
            ))
            .frame(width: width, height: 56)
            .clipped()
            .background(Color.white)
            .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: bar)
        renderer.scale = 3
        let image = try #require(renderer.uiImage)
        if let data = image.pngData() {
            try? data.write(to: FileManager.default.temporaryDirectory
                .appendingPathComponent("miniplayer_narrow_snapshot.png"))
        }
        let cgImage = try #require(image.cgImage)

        // The cover starts after the bar's own 16pt padding and is 24 to 44pt
        // wide depending on placement, so its whole first 20pt must be drawn.
        let coverStart = 16 / width
        #expect(Self.coverage(cgImage, in: CGRect(x: coverStart + 0.01, y: 0.3, width: 18 / width, height: 0.3), differsFrom: .white) > 0.5,
                "the cover must be drawn whole, not pushed off the leading edge")
        // The play glyph sits 16pt in from the trailing edge.
        #expect(Self.coverage(cgImage, in: CGRect(x: (width - 34) / width, y: 0.2, width: 18 / width, height: 0.5), differsFrom: .white) > 0.05,
                "the play button must be drawn inside the bar")
    }

    /// The fraction of sampled pixels in `unitRect` that differ from `ground`.
    private static func coverage(_ image: CGImage, in unitRect: CGRect, differsFrom ground: UIColor) -> Double {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        var gr: CGFloat = 0, gg: CGFloat = 0, gb: CGFloat = 0, ga: CGFloat = 0
        ground.getRed(&gr, green: &gg, blue: &gb, alpha: &ga)
        let bytesPerPixel = image.bitsPerPixel / 8
        let region = CGRect(
            x: unitRect.minX * CGFloat(image.width), y: unitRect.minY * CGFloat(image.height),
            width: unitRect.width * CGFloat(image.width), height: unitRect.height * CGFloat(image.height)
        )
        var total = 0, different = 0
        for y in stride(from: Int(region.minY), to: Int(region.maxY), by: 2) {
            for x in stride(from: Int(region.minX), to: Int(region.maxX), by: 2) {
                let offset = y * image.bytesPerRow + x * bytesPerPixel
                guard offset + 2 < CFDataGetLength(data) else { continue }
                total += 1
                let delta = abs(Int(bytes[offset]) - Int(gr * 255))
                    + abs(Int(bytes[offset + 1]) - Int(gg * 255))
                    + abs(Int(bytes[offset + 2]) - Int(gb * 255))
                if delta > 36 { different += 1 }
            }
        }
        return total == 0 ? 0 : Double(different) / Double(total)
    }

    /// Whether any pixel in `unitRect` (fractions of the image's own bounds)
    /// differs from pure black — the background this bar was rendered
    /// against — by more than anti-aliasing noise.
    private static func hasNonBackgroundPixel(_ image: CGImage, in unitRect: CGRect) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data)
        else { return false }

        let bytesPerPixel = image.bitsPerPixel / 8
        let bytesPerRow = image.bytesPerRow
        let region = CGRect(
            x: unitRect.minX * CGFloat(width),
            y: unitRect.minY * CGFloat(height),
            width: unitRect.width * CGFloat(width),
            height: unitRect.height * CGFloat(height)
        )

        for y in stride(from: Int(region.minY), to: Int(region.maxY), by: 2) {
            for x in stride(from: Int(region.minX), to: Int(region.maxX), by: 2) {
                let offset = y * bytesPerRow + x * bytesPerPixel
                guard offset + 2 < CFDataGetLength(data) else { continue }
                let r = bytes[offset], g = bytes[offset + 1], b = bytes[offset + 2]
                if r > 12 || g > 12 || b > 12 { return true }
            }
        }
        return false
    }
}
