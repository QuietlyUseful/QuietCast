import Foundation
import Testing
@testable import QuietCastCore

private let server = UUID()

private func manifest(
    _ name: String,
    bytes: Int64,
    completed: Bool = true,
    completedAt: Date? = Date(timeIntervalSince1970: 0),
    isKept: Bool = false
) -> DownloadManifest {
    let id = MediaID(serverID: server, kind: .audiobook, remoteID: name)
    return DownloadManifest(
        id: id,
        title: name,
        parts: [
            DownloadPart(
                index: 0,
                startOffset: 0,
                duration: 3_600,
                fileName: "part-0.mp3",
                state: completed ? .completed : .pending,
                downloadedBytes: bytes
            )
        ],
        completedAt: completed ? completedAt : nil,
        isKept: isKept
    )
}

private func id(_ name: String) -> MediaID {
    MediaID(serverID: server, kind: .audiobook, remoteID: name)
}

@Suite("Download policy")
struct DownloadPolicyTests {

    // MARK: - Quality

    @Test("Only the transcoded qualities ask the server to re-encode")
    func qualityMapsToStreamQuality() {
        #expect(DownloadQuality.original.streamQuality == .original)
        #expect(DownloadQuality.standard.streamQuality == .transcoded(maxBitRateKbps: 192, format: "mp3"))
        #expect(DownloadQuality.small.streamQuality == .transcoded(maxBitRateKbps: 96, format: "mp3"))
    }

    @Test("A server that cannot transcode is not offered a quality")
    func audiobookshelfIgnoresQuality() {
        // Not a preference so much as a fact: ABS sends the original file
        // whatever is asked, and a manifest claiming otherwise would describe a
        // file that does not exist.
        #expect(!ServerCapabilities.audiobookshelf().supportsTranscoding)
        #expect(ServerCapabilities.navidrome().supportsTranscoding)
    }

    // MARK: - Eviction

    @Test("Nothing is evicted without a limit, or under one")
    func evictsNothingWhenWithinBudget() {
        let manifests = [manifest("a", bytes: 900), manifest("b", bytes: 900)]

        #expect(DownloadEviction.candidates(manifests: manifests, limit: nil).isEmpty)
        #expect(DownloadEviction.candidates(manifests: manifests, limit: 5_000).isEmpty)
        // Exactly at the limit is within it.
        #expect(DownloadEviction.candidates(manifests: manifests, limit: 1_800).isEmpty)
    }

    @Test("The longest-finished go first, and only as many as the limit needs")
    func evictsOldestFirst() {
        let manifests = [
            manifest("newest", bytes: 500, completedAt: Date(timeIntervalSince1970: 300)),
            manifest("oldest", bytes: 500, completedAt: Date(timeIntervalSince1970: 100)),
            manifest("middle", bytes: 500, completedAt: Date(timeIntervalSince1970: 200))
        ]

        // 1500 on disk, 900 allowed: two must go, not all three.
        let evicted = DownloadEviction.candidates(manifests: manifests, limit: 900)

        #expect(evicted == [id("oldest"), id("middle")])
    }

    @Test("A part-finished download is never evicted")
    func sparesPartFinishedDownloads() {
        // Deleting it throws away the bytes already spent, and it is the one
        // thing on the list somebody is actually waiting for.
        let manifests = [
            manifest("downloading", bytes: 5_000, completed: false),
            manifest("finished", bytes: 500)
        ]

        #expect(DownloadEviction.candidates(manifests: manifests, limit: 100) == [id("finished")])
    }

    @Test("Kept downloads and whatever is playing are left alone")
    func sparesKeptAndPlaying() {
        let manifests = [
            manifest("kept", bytes: 500, completedAt: Date(timeIntervalSince1970: 100), isKept: true),
            manifest("playing", bytes: 500, completedAt: Date(timeIntervalSince1970: 200)),
            manifest("ordinary", bytes: 500, completedAt: Date(timeIntervalSince1970: 300))
        ]

        let evicted = DownloadEviction.candidates(
            manifests: manifests,
            limit: 100,
            protecting: id("playing")
        )

        // Both protected items are older than the one taken, so ordering alone
        // would have chosen them first.
        #expect(evicted == [id("ordinary")])
    }

    @Test("Everything being protected means nothing is deleted, not something")
    func evictsNothingWhenAllProtected() {
        let manifests = [
            manifest("kept", bytes: 5_000, isKept: true),
            manifest("playing", bytes: 5_000)
        ]

        let evicted = DownloadEviction.candidates(
            manifests: manifests,
            limit: 100,
            protecting: id("playing")
        )

        // Over the limit with nothing eligible: the honest outcome is to stay
        // over it rather than delete something that was ruled out.
        #expect(evicted.isEmpty)
    }

    @Test("A manifest with no completion date falls back to when it was pinned")
    func ordersByPinnedDateWhenCompletionIsUnknown() {
        // Manifests written before `completedAt` existed have none.
        var older = manifest("older", bytes: 500, completedAt: nil)
        older.pinnedAt = Date(timeIntervalSince1970: 100)
        var newer = manifest("newer", bytes: 500, completedAt: nil)
        newer.pinnedAt = Date(timeIntervalSince1970: 900)

        #expect(DownloadEviction.candidates(manifests: [newer, older], limit: 600) == [id("older")])
    }

    /// §3.91: by download date alone, the book fetched first and half heard
    /// went before the album fetched yesterday.
    @Test("What has been played goes before what is part heard, whatever was downloaded first")
    func playedGoesBeforePartHeard() {
        let halfHeard = manifest("half-heard", bytes: 500, completedAt: Date(timeIntervalSince1970: 100))
        let untouched = manifest("untouched", bytes: 500, completedAt: Date(timeIntervalSince1970: 500))
        let played = manifest("played", bytes: 500, completedAt: Date(timeIntervalSince1970: 900))
        let listening: (MediaID) -> DownloadListening = { item in
            switch item.remoteID {
            case "half-heard": .inProgress
            case "played": .played
            default: .untouched
            }
        }

        let all = [halfHeard, untouched, played]
        #expect(DownloadEviction.candidates(manifests: all, limit: 1_100, listening: listening) == [id("played")])
        #expect(DownloadEviction.candidates(manifests: all, limit: 600, listening: listening) == [id("played"), id("untouched")])
        // The limit is the listener's: with nothing else left, it is still met.
        #expect(DownloadEviction.candidates(manifests: all, limit: 100, listening: listening).last == id("half-heard"))
    }

    // MARK: - Keeping

    @Test("A manifest written before Keep existed still decodes")
    func decodesManifestsWithoutIsKept() throws {
        let json = """
        {"id":{"serverID":"11111111-2222-3333-4444-555555555555","kind":"audiobook",
               "remoteID":"book-1"},
         "title":"A book","parts":[],"quality":{"original":{}},
         "pinnedAt":0}
        """
        let decoded = try JSONDecoder().decode(DownloadManifest.self, from: Data(json.utf8))

        #expect(!decoded.isKept)
        #expect(decoded.title == "A book")
    }
}
