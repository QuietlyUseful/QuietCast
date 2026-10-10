import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import QuietCast
@testable import QuietCastCore

/// Numbers and images a server sent, which it could have sent wrong
/// (pre-submission hardening HS1 to HS5, HS7).
///
/// Each of these took the app down, hung it, or blanked a screen in the
/// hostile-server sweep: a `duration` of `1e300`, two track offsets that add
/// up to infinity, a server that answers every page with the first one, a
/// byte count of `Int64.max`, a song whose duration is a float, and a cover
/// that is a few hundred kilobytes and gigabytes of pixels.
@Suite("Hostile numbers and images")
@MainActor
struct HostileNumberTests {

    // MARK: - HS1: huge finite numbers

    @Test("Saturating conversion holds at both ends and for NaN")
    func saturating() {
        #expect(Int(saturating: 1e300) == .max)
        #expect(Int(saturating: -1e300) == .min)
        #expect(Int(saturating: .nan) == 0)
        #expect(Int(saturating: 42.9) == 42)
        #expect(Int64.saturatingSum([.max, .max]) == .max)
    }

    @Test("Every formatter survives a server's absurd duration")
    func formattersSurvive() {
        // Each of these was `Int(seconds)`, which traps on 1e300.
        for absurd in [1e300, Double.greatestFiniteMagnitude, 9.3e18] {
            #expect(!Timecode.long(absurd).isEmpty)
            #expect(!Timecode.short(absurd).isEmpty)
            #expect(!absurd.formattedDuration.isEmpty)
            #expect(!CarPlayContent.durationText(absurd).isEmpty)
            let bookmark = Bookmark(itemID: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"), time: absurd, title: "Mark")
            #expect(!bookmark.id.isEmpty)
        }
        #expect(Timecode.long(-1e300) == "0:00:00")
    }

    // MARK: - HS2: infinity reaching a request body

    private func session(_ tracks: String) throws -> [ABSPlaybackSession.AudioTrack] {
        try JSONDecoder().decode([ABSPlaybackSession.AudioTrack].self, from: Data(tracks.utf8))
    }

    @Test("Tracks whose numbers are not a recording are dropped, and the rest still play")
    func absurdTracksDropped() throws {
        let tracks = try session("""
        [{"index":1,"startOffset":0,"duration":60,"contentUrl":"/a.mp3"},
         {"index":2,"startOffset":1.7e308,"duration":1.7e308,"contentUrl":"/b.mp3"},
         {"index":3,"startOffset":60,"duration":1e300,"contentUrl":"/c.mp3"}]
        """)
        let timeline = ABSPlaybackSession.timeline(of: tracks) { URL(string: "https://books.example.test\($0)") }
        #expect(timeline.parts.count == 1)
        #expect(timeline.duration.isFinite)
        #expect(timeline.duration == 60)
    }

    @Test("A progress report with an infinite position is still a valid body")
    func progressBodyFinite() throws {
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        for (position, duration) in [(Double.infinity, 3_600.0), (Double.nan, 1e300), (30, Double.infinity)] {
            let entry = LocalProgress(id: id, position: position, duration: duration, isFinished: false, updatedAt: Date())
            let body = AudiobookshelfServer.progressBody(for: entry, rule: nil)
            // `JSONSerialization` raises an Objective-C exception, which
            // Swift cannot catch, for a body this says is invalid.
            #expect(JSONSerialization.isValidJSONObject(body), "\(position), \(duration)")
        }
        #expect(throws: ServerError.self) { try AudiobookshelfServer.jsonBody(["currentTime": Double.infinity]) }
    }

    // MARK: - HS3: a server going round in circles

    private actor RepeatingServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob"
        )
        private(set) var requests = 0

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            // So the watchdog can end the unfixed loop as a failure, not a hang.
            try Task.checkCancellation()
            await Task.yield()
            requests += 1
            // The first page, every time, with more promised.
            let entries = (0..<3).map { index in
                MediaEntry(id: MediaID(serverID: descriptor.id, kind: .music, remoteID: "t\(index)"), role: .track, title: "Track \(index)")
            }
            return BrowsePage(entries: entries, offset: request.offset, totalCount: nil, hasMore: true)
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    @Test("Browsing everything stops when a server answers every page with the first")
    func repeatingPageEnds() async throws {
        let server = RepeatingServer()
        let target = BrowseRequest.Target.album(id: "album")
        let fetch = Task { try await server.fullBrowse(target: target, pageSize: 3) }
        // Bounded by the test, not by the code under test: without the fix
        // this never returns.
        let watchdog = Task { try await Task.sleep(for: .seconds(10)); fetch.cancel() }
        let page = try await fetch.value
        watchdog.cancel()
        #expect(page.entries.count == 3)
        #expect(await server.requests <= 2)
    }

    // MARK: - HS4: byte counts that overflow

    @Test("Download progress survives byte counts that add up past Int64")
    func byteSumsSaturate() {
        let parts = (0..<2).map { index in
            DownloadPart(index: index, startOffset: 0, duration: 60, fileName: "\(index).mp3", expectedBytes: .max, downloadedBytes: 10)
        }
        let manifest = DownloadManifest(id: MediaID(serverID: UUID(), kind: .music, remoteID: "a"), title: "Album", parts: parts)
        #expect(manifest.fractionCompleted >= 0)
        #expect(manifest.fractionCompleted <= 1)
    }

    // MARK: - HS5: one odd element

    @Test("One song the model cannot read leaves the rest of the album")
    func oneBadSongKeepsTheRest() throws {
        struct Album: Decodable { @SubsonicList var song: [SubsonicSong] }
        let json = """
        {"song":[{"id":"1","title":"One"},{"id":2,"title":"Two"},{"id":"3","title":"Three","duration":200.5},{"id":"4","title":"Four"}]}
        """
        let album = try JSONDecoder().decode(Album.self, from: Data(json.utf8))
        #expect(album.song.map(\.id) == ["1", "4"])
    }

    @Test("A chapter with no end does not stop the book decoding")
    func lenientChapters() throws {
        let json = """
        [{"id":0,"start":0,"end":600,"title":"One"},{"id":"1","start":600,"title":"Two"},{"id":2,"start":1200,"end":1e300,"title":"Three"}]
        """
        let chapters = try JSONDecoder().decode([ABSChapter].self, from: Data(json.utf8))
        #expect(chapters.count == 3)
        #expect(chapters.domainChapters.map(\.title) == ["One"])
    }

    // MARK: - HS7: pixels, not bytes

    /// A real PNG of one colour, `side` pixels square.
    private func png(side: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test("A cover is decoded at the size asked for")
    func coverIsThumbnailed() throws {
        let image = try #require(CoverDecoding.thumbnail(try png(side: 900), maxPixelSize: 180))
        #expect(max(image.width, image.height) <= 180)
    }

    @Test("An image claiming more pixels than a cover has is not decoded at all")
    func pixelBombRefused() throws {
        // Small in bytes, and over the limit in pixels: the shape of the bomb,
        // at a size a test can afford to make.
        let data = try png(side: 300)
        #expect(data.count < 16 * 1024)
        #expect(CoverDecoding.thumbnail(data, maxPixelSize: 180, maximumSourcePixels: 300 * 300 - 1) == nil)
        #expect(CoverDecoding.thumbnail(data, maxPixelSize: 180, maximumSourcePixels: 300 * 300) != nil)
    }

    @Test("Every cover decoded from a server goes through the thumbnailer")
    func noWholeDecodes() throws {
        // The Watch payload and the lock screen drew the whole image; the
        // Watch app's own decode reads the phone's 180-pixel JPEG, not a server's.
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for folder in ["QuietCastCore", "QuietCast"] {
            let files = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let source = try String(contentsOf: file, encoding: .utf8)
                    .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                for decode in ["UIImage(data:", "PlatformImage(data:", "NSImage(data:", "CGImageSourceCreateImageAtIndex"] {
                    #expect(!source.contains(decode), "\(file.lastPathComponent) decodes with \(decode)")
                }
            }
        }
    }
}
