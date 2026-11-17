import Foundation
import Testing
@testable import QuietCastCore

/// The Downloads screen shows what the listener chose to download: a
/// playlist, an album, a show, a book. Not its files.
@Suite("Downloads screen sections")
struct DownloadSectionsTests {

    private let server = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func track(_ n: Int, of playlist: String, state: DownloadPart.State) -> DownloadManifest {
        var manifest = DownloadManifest(
            id: MediaID(serverID: server, kind: .music, remoteID: "t\(n)"),
            title: "Track \(n)",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 200, fileName: "part-0.flac")]
        )
        manifest.groupID = playlist
        manifest.groupTitle = "Musicals"
        manifest.groupIndex = n
        manifest.groupIsPlaylist = true
        manifest.parts[0].state = state
        return manifest
    }

    /// The report: a playlist being downloaded appeared as each of its tracks.
    @Test("A playlist mid-download is one row, not one per track")
    func playlistInFlightIsOneGroup() throws {
        let manifests = [
            track(1, of: "pl-1", state: .completed),
            track(2, of: "pl-1", state: .downloading(fractionCompleted: 0.5)),
            track(3, of: "pl-1", state: .pending),
            track(4, of: "pl-1", state: .pending)
        ]
        let sections = DownloadSections(manifests: manifests)

        #expect(sections.downloading.count == 1)
        let group = try #require(sections.downloading.first)
        #expect(group.title == "Musicals")
        #expect(group.manifests.count == 4)
        #expect(group.completedCount == 1)
        #expect(abs(group.fractionCompleted - 0.375) < 0.001)
        // And not also listed as complete underneath, half of it.
        #expect(sections.complete.isEmpty)
    }

    @Test("A finished playlist moves to its kind")
    func finishedPlaylistIsComplete() {
        let manifests = (1...3).map { track($0, of: "pl-1", state: .completed) }
        let sections = DownloadSections(manifests: manifests)
        #expect(sections.downloading.isEmpty)
        #expect(sections.complete.first?.kind == .music)
        #expect(sections.complete.first?.groups.count == 1)
    }

    @Test("A playlist that stopped with a failure needs attention as a whole")
    func failedPlaylistNeedsAttention() {
        let manifests = [
            track(1, of: "pl-1", state: .completed),
            track(2, of: "pl-1", state: .failed(reason: "Server returned 500."))
        ]
        let sections = DownloadSections(manifests: manifests)
        #expect(sections.needsAttention.count == 1)
        #expect(sections.complete.isEmpty)
    }

    /// The report (2026-10-21): a 78-track playlist of lossless files over a
    /// slow uplink read "0 of 78" with a bar a 78th wide while three transfers
    /// ran, and was taken for stuck. The bytes so far must be on the line.
    @Test("A group still arriving says how much has come so far")
    @MainActor
    func subtitleCarriesBytesInFlight() throws {
        var moving = track(2, of: "pl-1", state: .downloading(fractionCompleted: 0.4))
        moving.parts[0].downloadedBytes = 12_197_332
        let manifests = [track(1, of: "pl-1", state: .pending), moving, track(3, of: "pl-1", state: .pending)]
        let group = try #require(DownloadSections(manifests: manifests).downloading.first)

        let line = DownloadsDisplay.subtitle(for: group)
        #expect(line.contains(SettingsSummary.bytes(12_197_332)))

        // Before a byte has arrived there is nothing to say but the count.
        let waiting = try #require(DownloadSections(manifests: [track(1, of: "pl-1", state: .pending)]).downloading.first)
        #expect(!DownloadsDisplay.subtitle(for: waiting).contains(SettingsSummary.bytes(0)))
    }

    @Test("Two playlists downloading at once are two rows")
    func twoPlaylists() {
        let manifests = [
            track(1, of: "pl-1", state: .pending),
            track(2, of: "pl-2", state: .pending)
        ]
        #expect(DownloadSections(manifests: manifests).downloading.count == 2)
    }
}
