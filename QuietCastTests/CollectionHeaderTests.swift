import Foundation
import Testing
@testable import QuietCastCore

/// The top of a collection's page, which both apps draw from
/// (`CollectionHeader`, `CollectionDownloadState`, `CollectionAction`).
@Suite("A collection page's header")
struct CollectionHeaderTests {
    private let server = UUID()

    private func entry(
        _ remote: String,
        _ kind: MediaKind = .music,
        _ role: MediaEntry.Role = .track,
        subtitle: String? = nil,
        duration: TimeInterval? = 60,
        parentID: String? = nil
    ) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: remote),
            role: role,
            title: remote,
            subtitle: subtitle,
            duration: duration,
            parentID: parentID
        )
    }

    private func manifest(_ entry: MediaEntry, _ state: DownloadPart.State, bytes: (Int64, Int64)? = nil) -> DownloadManifest {
        DownloadManifest(
            id: entry.id,
            title: entry.title,
            parts: [DownloadPart(
                index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3", state: state,
                expectedBytes: bytes?.1, downloadedBytes: bytes?.0 ?? 0
            )]
        )
    }

    private var album: MediaEntry { entry("album", .music, .album, subtitle: "Artist", parentID: "artist-1") }
    private var tracks: [MediaEntry] { (1...3).map { entry("t\($0)") } }

    @Test("An album names its artist; a playlist or an artist does not repeat its count")
    func makerLine() {
        #expect(CollectionHeader(parent: album, children: tracks).makerLine == "Artist")
        #expect(CollectionHeader(parent: entry("p", .music, .playlist, subtitle: "3 tracks"), children: tracks).makerLine == nil)
        #expect(CollectionHeader(parent: entry("a", .music, .artist, subtitle: "4 albums"), children: []).makerLine == nil)
    }

    @Test("The facts count every track, add their length, and say how much is offline")
    func facts() {
        let header = CollectionHeader(parent: album, children: tracks)
        #expect(header.facts(downloadedCount: 0) == "3 tracks · 3m")
        #expect(header.facts(downloadedCount: 1) == "3 tracks · 3m · 1 offline")
        #expect(header.facts(downloadedCount: 3) == "3 tracks · 3m · Downloaded")
    }

    @Test("A half-paged list states the server's count and no running time")
    func paging() {
        let header = CollectionHeader(parent: album, children: tracks, hasMore: true, totalCount: 40)
        #expect(header.facts(downloadedCount: 0) == "40 tracks")
    }

    @Test("While nothing is loaded, an artist's own count stands in")
    func artistFallsBackToItsSubtitle() {
        let artist = entry("a", .music, .artist, subtitle: "4 albums")
        #expect(CollectionHeader(parent: artist, children: []).factsLine(downloadedCount: 0) == "4 albums")
    }

    @Test("A series counts books, a show counts episodes")
    func nouns() {
        #expect(CollectionHeader.countText(2, under: entry("s", .audiobook, .series)) == "2 books")
        #expect(CollectionHeader.countText(2, under: entry("p", .podcast, .podcast)) == "2 episodes")
    }

    @Test("A book in progress leads with the time left, then chapters, then offline")
    func bookFacts() {
        let book = entry("b", .audiobook, .book, duration: 7200)
        let progress = LocalProgress(id: book.id, position: 3600, duration: 7200, isFinished: false, updatedAt: Date())
        #expect(CollectionHeader.bookFacts(book, chapterCount: 12, progress: progress, isDownloaded: true)
            == "\(TimeInterval(3600).formattedRemaining) · 12 chapters · Downloaded")
        #expect(CollectionHeader.bookFacts(book, chapterCount: 0, progress: nil, isDownloaded: false) == "2h 0m")
    }

    @Test("Download all: available, then progress, then done and no longer a button")
    func downloadState() {
        let tracks = tracks
        var manifests: [MediaID: DownloadManifest] = [:]
        let state = { CollectionDownloadState(playable: tracks, manifest: { manifests[$0] }) }
        #expect(state() == .available)
        #expect(state().isEnabled)

        manifests[tracks[0].id] = manifest(tracks[0], .completed)
        #expect(state() == .available)

        manifests[tracks[1].id] = manifest(tracks[1], .downloading(fractionCompleted: 0.5), bytes: (50, 100))
        manifests[tracks[2].id] = manifest(tracks[2], .pending)
        #expect(state() == .downloading(fraction: 0.25))
        #expect(!state().isEnabled)

        manifests[tracks[1].id] = manifest(tracks[1], .completed)
        manifests[tracks[2].id] = manifest(tracks[2], .completed)
        #expect(state() == .complete)
        #expect(!state().isEnabled)
    }

    @Test("A failed track leaves Download all on offer, to fetch it again")
    func failedIsAvailable() {
        let tracks = tracks
        let manifests = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, manifest($0, .completed)) })
            .merging([tracks[2].id: manifest(tracks[2], .failed(reason: "x"))]) { $1 }
        #expect(CollectionDownloadState(playable: tracks, manifest: { manifests[$0] }) == .available)
    }

    @Test("More: queueing for anything playable, the artist from an album only, removal once something is here")
    func moreActions() {
        #expect(CollectionHeader(parent: album, children: tracks).actions(downloadedCount: 0) == [.playNext, .addToQueue, .goToArtist])
        #expect(CollectionHeader(parent: album, children: tracks).actions(downloadedCount: 2).last == .removeDownloads)
        let playlist = entry("p", .music, .playlist)
        #expect(CollectionHeader(parent: playlist, children: tracks).actions(downloadedCount: 0) == [.playNext, .addToQueue])
        // An album with no artist id is offered no guess.
        let anonymous = entry("album", .music, .album, subtitle: "Artist")
        #expect(!CollectionHeader(parent: anonymous, children: tracks).actions(downloadedCount: 0).contains(.goToArtist))
    }

    @Test("The album's badge is its worst track, and waits for the whole album")
    func qualityTier() {
        let flac = AudioQuality(format: "flac", contentType: "audio/flac", bitRateKbps: 900, sampleRateHz: 44100, bitDepth: 16, channelCount: 2)
        let hiRes = AudioQuality(format: "flac", contentType: "audio/flac", bitRateKbps: 2900, sampleRateHz: 96000, bitDepth: 24, channelCount: 2)
        let mp3 = AudioQuality(format: "mp3", contentType: "audio/mpeg", bitRateKbps: 320, sampleRateHz: 44100, channelCount: 2)
        func track(_ id: String, _ quality: AudioQuality) -> MediaEntry {
            MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: id), role: .track, title: id, quality: quality)
        }
        let allHiRes = CollectionHeader(parent: album, children: [track("a", hiRes), track("b", hiRes)])
        #expect(allHiRes.qualityTier == .hiRes)
        #expect(allHiRes.qualityTier?.collectionLabel == "Hi-Res")
        let mixed = CollectionHeader(parent: album, children: [track("a", hiRes), track("b", flac)])
        #expect(mixed.qualityTier == .lossless, "one CD-quality track makes the album lossless, not hi-res")
        let oneLossy = CollectionHeader(parent: album, children: [track("a", hiRes), track("b", mp3)])
        #expect(oneLossy.qualityTier?.collectionLabel == nil, "lossy says nothing")
        let paging = CollectionHeader(parent: album, children: [track("a", hiRes)], hasMore: true, totalCount: 12)
        #expect(paging.qualityTier == nil, "not until every track is in")
    }
}

/// A new bookmark's name (`PlayerBookmarks`), which both players give it.
@Suite("A new bookmark's name")
struct BookmarkTitleTests {
    @Test("The chapter's title, or else the time")
    func title() {
        let chapter = Chapter(id: 3, title: "Book II", start: 300, end: 900)
        #expect(PlayerBookmarks.title(at: 420, chapter: chapter) == "Book II")
        #expect(PlayerBookmarks.title(at: 420, chapter: nil) == Timecode.short(420))
    }
}
