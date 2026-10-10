import Foundation
import Testing
@testable import QuietCastCore

@Suite("Download manifest")
struct DownloadManifestTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func book() -> MediaID {
        MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1")
    }

    /// A three-file book: 100s, 200s, 50s.
    private func manifest(states: [DownloadPart.State]) -> DownloadManifest {
        let durations: [TimeInterval] = [100, 200, 50]
        var offset: TimeInterval = 0
        var parts: [DownloadPart] = []

        for (index, duration) in durations.enumerated() {
            parts.append(
                DownloadPart(
                    index: index,
                    startOffset: offset,
                    duration: duration,
                    fileName: "part-\(index).audio",
                    state: states[index]
                )
            )
            offset += duration
        }
        return DownloadManifest(id: book(), title: "The Long Corridor", parts: parts)
    }

    // MARK: - Aggregate state

    @Test("All parts done means playable offline")
    func completed() {
        let manifest = manifest(states: [.completed, .completed, .completed])
        #expect(manifest.state == .completed)
        #expect(manifest.state.isPlayableOffline)
        #expect(manifest.offlineLimit == nil)
    }

    @Test("Nothing started yet is queued")
    func queued() {
        #expect(manifest(states: [.pending, .pending, .pending]).state == .queued)
    }

    @Test("A part failing while others work does not fail the item")
    func failureWhileWorking() {
        // The retry can happen once everything settles; reporting failure while
        // parts are still arriving would flicker.
        let manifest = manifest(states: [.completed, .downloading(fractionCompleted: 0.5), .failed(reason: "x")])
        if case .downloading = manifest.state {} else {
            Issue.record("Expected still downloading, got \(manifest.state)")
        }
    }

    @Test("A part failing once nothing is in flight makes the item partial")
    func partial() {
        let manifest = manifest(states: [.completed, .completed, .failed(reason: "Server unreachable")])
        #expect(manifest.state == .partial(completedParts: 2, totalParts: 3))
        #expect(!manifest.state.isPlayableOffline)
    }

    @Test("Everything failing fails the item, with a reason")
    func failed() {
        let manifest = manifest(states: [
            .failed(reason: "Sign-in expired."), .failed(reason: "x"), .failed(reason: "y")
        ])
        #expect(manifest.state == .failed(reason: "Sign-in expired."))
    }

    // MARK: - The number that must not lie

    @Test("Offline playback stops where the first missing part begins")
    func offlineLimitIsFirstGap() {
        // A book with parts one and three is playable to 100 seconds, not 350.
        // Saying otherwise is how an offline player runs out mid-tunnel.
        let manifest = manifest(states: [.completed, .failed(reason: "x"), .completed])
        #expect(manifest.offlineLimit == 100)
    }

    @Test("A gap at the very start means nothing is playable offline")
    func offlineLimitAtZero() {
        let manifest = manifest(states: [.pending, .completed, .completed])
        #expect(manifest.offlineLimit == 0)
    }

    // MARK: - Progress

    @Test("Progress uses bytes when every part has reported them")
    func byteWeightedProgress() {
        var manifest = manifest(states: [.completed, .downloading(fractionCompleted: 0.5), .pending])
        manifest.parts[0].expectedBytes = 1_000
        manifest.parts[0].downloadedBytes = 1_000
        manifest.parts[1].expectedBytes = 3_000
        manifest.parts[1].downloadedBytes = 1_500
        manifest.parts[2].expectedBytes = 1_000

        // 2,500 of 5,000 bytes, not two of three parts.
        #expect(abs(manifest.fractionCompleted - 0.5) < 0.001)
    }

    @Test("Progress falls back to counting parts when sizes are unknown")
    func partWeightedProgress() {
        let manifest = manifest(states: [.completed, .downloading(fractionCompleted: 0.5), .pending])
        #expect(abs(manifest.fractionCompleted - 0.5) < 0.001)
    }

    // MARK: - Building and localising

    @Test("A manifest mirrors the item's timeline")
    func buildsFromTimeline() {
        let item = PlaybackItem(
            id: book(),
            title: "The Long Corridor",
            timeline: Timeline(sequentialDurations: [
                (100, .remote(URL(string: "https://x.test/a")!)),
                (200, .remote(URL(string: "https://x.test/b")!))
            ])
        )
        let manifest = DownloadManifest.make(for: item)

        #expect(manifest.parts.count == 2)
        #expect(manifest.parts.map(\.startOffset) == [0, 100])
        // Named by index: a stream URL carries auth and is not a stable identity.
        // The extension stays a placeholder until the response reveals the real
        // container type, since the URL rarely carries one.
        #expect(manifest.parts.map(\.fileName) == ["part-0.pending", "part-1.pending"])
    }

    @Test("Completed parts play from disk; unfinished ones keep streaming")
    func localisesCompletedPartsOnly() {
        let remote = Timeline(sequentialDurations: [
            (100, .remote(URL(string: "https://x.test/a")!)),
            (200, .remote(URL(string: "https://x.test/b")!)),
            (50, .remote(URL(string: "https://x.test/c")!))
        ])
        let manifest = manifest(states: [.completed, .pending, .completed])
        let directory = URL(fileURLWithPath: "/tmp/quietcast")

        let localised = manifest.localisedTimeline(remote, directory: directory)

        #expect(localised.parts[0].source.isLocal)
        // Still streamable when there is a connection, and honestly unavailable
        // when there is not.
        #expect(!localised.parts[1].source.isLocal)
        #expect(localised.parts[2].source.isLocal)
        #expect(localised.duration == remote.duration)
    }

    @Test("A manifest carries artwork so Downloads works offline")
    func manifestCarriesArtwork() {
        // The Downloads screen must draw covers without a reachable server,
        // which is rather the point of a downloads screen.
        var manifest = manifest(states: [.completed, .completed, .completed])
        manifest.artworkURL = URL(string: "https://books.test/cover")

        let encoded = try! JSONEncoder().encode(manifest)
        let decoded = try! JSONDecoder().decode(DownloadManifest.self, from: encoded)
        #expect(decoded.artworkURL?.absoluteString == "https://books.test/cover")
    }

    @Test("The container type is read from the response, not guessed")
    func resolvesAudioExtension() {
        // A file saved without a usable extension downloads perfectly and then
        // refuses to play: AVFoundation reads the extension to decide how to
        // decode, and Audiobookshelf's URLs end in an opaque file ID.
        #expect(
            DownloadManager.audioExtension(
                suggested: "Episode 12.mp3", mimeType: nil, url: nil
            ) == "mp3"
        )
        #expect(
            DownloadManager.audioExtension(
                suggested: nil, mimeType: "audio/mpeg", url: nil
            ) == "mp3"
        )
        #expect(
            DownloadManager.audioExtension(
                suggested: nil, mimeType: "audio/x-m4a", url: nil
            ) == "m4a"
        )
        #expect(
            DownloadManager.audioExtension(
                suggested: nil, mimeType: nil,
                url: URL(string: "https://x.test/track.flac")
            ) == "flac"
        )
    }

    @Test("An unrecognisable response yields no extension rather than a wrong one")
    func rejectsUnknownType() {
        // Audiobookshelf serves files as /api/items/{id}/file/{ino} — no
        // extension anywhere in the path.
        #expect(
            DownloadManager.audioExtension(
                suggested: nil, mimeType: "application/octet-stream",
                url: URL(string: "https://books.test/api/items/li_1/file/258488")
            ) == nil
        )
    }

    @Test("Folder names stay filesystem-safe and unique")
    func folderNames() {
        let awkward = MediaID(serverID: server, kind: .podcast, remoteID: "a/b", subID: "c:d")
        let name = DownloadStore.folderName(for: awkward)

        #expect(!name.contains("/"))
        #expect(!name.contains(".."))
        #expect(name != DownloadStore.folderName(for: book()))
    }
}
