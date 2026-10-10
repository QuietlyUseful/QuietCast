import Foundation
import Testing
@testable import QuietCastCore

/// Can `PinnedURLSession` load a `file://` URL?
///
/// This is not a regression test for a fix. It is the measurement §5.2 asked
/// for: the car draws its whole Now Playing background from the cover, and for
/// a downloaded item that cover is a local file. `NowPlayingPresenter` hands it
/// to `PinnedURLSession` with no special case, while `ArtworkCache.fetch`
/// handles the identical input with an explicit `isFileURL` branch — two
/// resolvers for one reference type, which is the shape of §3.45 and §3.58 and
/// has been the wrong half twice.
///
/// If this passes, `NowPlayingPresenter` needs nothing and the finding is
/// answered. If it fails, a downloaded album has no cover in the car.
@Suite("A local cover through the pinned session")
struct PinnedSessionFileURLTests {
    @Test("A file:// URL loads through PinnedURLSession")
    func loadsLocalFile() async throws {
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-pin-file-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appending(path: "cover.bin")
        let expected = Data((0..<2048).map { UInt8($0 % 251) })
        try expected.write(to: file)

        let (data, _) = try await PinnedURLSession.shared.data(from: file)
        #expect(data == expected)
    }
}
