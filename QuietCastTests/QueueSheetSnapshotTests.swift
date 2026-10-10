import SwiftUI
import Testing
import UIKit
@testable import QuietCast
@testable import QuietCastCore

/// The Queue sheet shows no red delete discs (forensic audit V2).
///
/// It was held permanently in edit mode, so every Up Next row carried a red
/// disc, while its own footer said "Swipe to remove", which edit mode turns
/// off. A `List` is UIKit underneath and `ImageRenderer` cannot draw one, so
/// this hosts the real sheet in the test host's window and draws that.
@MainActor
struct QueueSheetSnapshotTests {

    private final class SilentSession: AudioSessionControlling, @unchecked Sendable {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-0000000000A2")!

    /// A controller holding a four-track album, paused on the first track.
    /// Real local files, not unreachable URLs: `AVQueuePlayer` discards what it
    /// cannot load and moves on by itself, which would empty Up Next under the
    /// test (standing warning, §3.37).
    private func controllerWithQueue() async throws -> (PlaybackController, URL) {
        let made = try TestAudio.makeFiles(count: 4, seconds: 30)
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...4).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                subtitle: "Ari Groover",
                ordinal: number
            )
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 30,
                timeline: .single(duration: 30, source: .local(made.urls[number - 1]))
            )
        }
        await controller.play(entries: entries, startingAt: 0)
        controller.pause()
        return (controller, made.directory)
    }

    private func draw(_ sheet: QueueSheet, name: String) async throws -> UIImage {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIHostingController(rootView: sheet
            .environment(ServerStore(
                credentials: InMemoryCredentialStore(),
                defaults: UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
            ))
            .environment(\.colorScheme, .dark)
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Let the list lay out and settle its edit-mode chrome.
        try await Task.sleep(for: .milliseconds(800))
        host.view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
        let image = renderer.image { _ in
            _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        if let data = image.pngData() {
            try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png"))
        }
        return image
    }

    @Test("Browsing the queue shows no delete discs")
    func browsingShowsNoDeleteDiscs() async throws {
        let (controller, directory) = try await controllerWithQueue()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(controller.queue.upNext.count == 3)

        let image = try await draw(QueueSheet(controller: controller), name: "queuesheet_browsing")
        let cgImage = try #require(image.cgImage)
        #expect(!Self.hasSystemRed(cgImage, in: CGRect(x: 0, y: 0, width: 0.25, height: 1)))
    }

    @Test("Reordering shows handles without delete discs")
    func reorderingShowsNoDeleteDiscs() async throws {
        let (controller, directory) = try await controllerWithQueue()
        defer { try? FileManager.default.removeItem(at: directory) }

        let image = try await draw(
            QueueSheet(controller: controller, isReordering: true),
            name: "queuesheet_reordering"
        )
        let cgImage = try #require(image.cgImage)
        #expect(!Self.hasSystemRed(cgImage, in: CGRect(x: 0, y: 0, width: 0.25, height: 1)))
    }

    /// Whether `unitRect` holds the delete disc's system red. Drawn into a
    /// buffer whose layout is stated here, inside the closure that owns it,
    /// for the reasons `TrackRowSnapshotTests.hasNonBackgroundPixel` records.
    private static func hasSystemRed(_ image: CGImage, in unitRect: CGRect) -> Bool {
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
                    let r = Int(bytes[offset]), g = Int(bytes[offset + 1]), b = Int(bytes[offset + 2])
                    if r > 200, g < 90, b < 90 { return true }
                }
            }
            return false
        }
    }
}
