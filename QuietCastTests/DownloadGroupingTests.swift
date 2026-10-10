import Foundation
import Testing
@testable import QuietCastCore

private let serverID = UUID(uuidString: "AAAAAAAA-2222-3333-4444-555555555555")!

private func makeID(_ remote: String, kind: MediaKind, subID: String? = nil) -> MediaID {
    MediaID(serverID: serverID, kind: kind, remoteID: remote, subID: subID)
}

private func completedPart() -> DownloadPart {
    DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3", state: .completed)
}

private func manifest(
    _ remote: String,
    kind: MediaKind,
    subID: String? = nil,
    title: String = "Some title",
    subtitle: String? = nil,
    completedAt: Date? = nil,
    pinnedAt: Date = Date(),
    artworkURL: URL? = nil,
    downloadedBytes: Int64 = 0,
    groupID: String? = nil,
    groupTitle: String? = nil,
    groupIndex: Int? = nil
) -> DownloadManifest {
    var part = completedPart()
    part.downloadedBytes = downloadedBytes
    return DownloadManifest(
        id: makeID(remote, kind: kind, subID: subID),
        title: title,
        subtitle: subtitle,
        parts: [part],
        pinnedAt: pinnedAt,
        completedAt: completedAt,
        artworkURL: artworkURL,
        groupID: groupID,
        groupTitle: groupTitle,
        groupIndex: groupIndex
    )
}

@Suite("Download grouping")
struct DownloadGroupingTests {

    @Test("Two episodes of the same show group together, under the show's own item id")
    func episodesGroupByShow() {
        let manifests = [
            manifest("show-1", kind: .podcast, subID: "ep-1", title: "Low Tide", subtitle: "Field Notes"),
            manifest("show-1", kind: .podcast, subID: "ep-2", title: "High Water", subtitle: "Field Notes")
        ]

        let groups = DownloadGrouping.groups(from: manifests)

        #expect(groups.count == 1)
        #expect(groups.first?.kind == .podcast)
        #expect(groups.first?.title == "Field Notes")
        #expect(groups.first?.manifests.count == 2)
    }

    @Test("Two shows never merge, even with the same displayed title")
    func differentShowsDoNotMerge() {
        // The grouping key is the show's remote id, not its text, precisely so
        // two differently-identified shows that happen to share a name (or a
        // manifest saved before the subtitle fix) don't collapse into one.
        let manifests = [
            manifest("show-1", kind: .podcast, subID: "ep-1", subtitle: "Field Notes"),
            manifest("show-2", kind: .podcast, subID: "ep-1", subtitle: "Field Notes")
        ]

        #expect(DownloadGrouping.groups(from: manifests).count == 2)
    }

    @Test("A show with one downloaded episode is still its own group")
    func singleEpisodeGroup() {
        let groups = DownloadGrouping.groups(
            from: [manifest("show-1", kind: .podcast, subID: "ep-1", subtitle: "Field Notes")]
        )
        #expect(groups.count == 1)
        #expect(groups.first?.manifests.count == 1)
    }

    @Test("Music tracks group by artist, the only signal a download carries")
    func tracksGroupByArtist() {
        let manifests = [
            manifest("track-1", kind: .music, title: "Aurora", subtitle: "Halflight"),
            manifest("track-2", kind: .music, title: "Static", subtitle: "Halflight")
        ]

        let groups = DownloadGrouping.groups(from: manifests)

        #expect(groups.count == 1)
        #expect(groups.first?.title == "Halflight")
        #expect(groups.first?.manifests.count == 2)
    }

    @Test("Two artists' tracks don't merge")
    func differentArtistsDoNotMerge() {
        let manifests = [
            manifest("track-1", kind: .music, subtitle: "Halflight"),
            manifest("track-2", kind: .music, subtitle: "Wren Aldous")
        ]

        #expect(DownloadGrouping.groups(from: manifests).count == 2)
    }

    @Test("A track with no captured artist stays its own group rather than merging with other untagged tracks")
    func tracksWithNoArtistDoNotMerge() {
        let manifests = [
            manifest("track-1", kind: .music, subtitle: nil),
            manifest("track-2", kind: .music, subtitle: nil)
        ]

        #expect(DownloadGrouping.groups(from: manifests).count == 2)
    }

    @Test("Tracks downloaded from the same playlist or album group together even with different credited artists")
    func tracksGroupByPlaylistOverArtist() {
        // A cast recording — found from a real download of "Beetlejuice: The
        // Musical" — credits a different combination of performers on nearly
        // every track. Grouping by `subtitle` alone left the album scattered
        // across as many near-singleton groups as it had tracks; `groupID`,
        // captured once from the album screen the download started from, is
        // what a listener actually means by "the album."
        let manifests = [
            manifest(
                "track-1", kind: .music, title: "That Beautiful Sound",
                subtitle: "Alex Brightman, Sophia Anne Caruso & Beetlejuice Cast",
                groupID: "album-42", groupTitle: "Beetlejuice (Original Cast Recording)"
            ),
            manifest(
                "track-2", kind: .music, title: "No Reason",
                subtitle: "Leslie Kritzer & Sophia Anne Caruso",
                groupID: "album-42", groupTitle: "Beetlejuice (Original Cast Recording)"
            )
        ]

        let groups = DownloadGrouping.groups(from: manifests)

        #expect(groups.count == 1)
        #expect(groups.first?.title == "Beetlejuice (Original Cast Recording)")
        #expect(groups.first?.manifests.count == 2)
    }

    @Test("Two albums with tracks that share an artist name still don't merge")
    func differentAlbumsDoNotMerge() {
        let manifests = [
            manifest("track-1", kind: .music, subtitle: "Same Artist", groupID: "album-1", groupTitle: "Album One"),
            manifest("track-2", kind: .music, subtitle: "Same Artist", groupID: "album-2", groupTitle: "Album Two")
        ]

        #expect(DownloadGrouping.groups(from: manifests).count == 2)
    }

    @Test("A track downloaded on its own, with no captured album, still falls back to grouping by artist")
    func tracksWithoutGroupIDFallBackToArtist() {
        let manifests = [
            manifest("track-1", kind: .music, subtitle: "Halflight", groupID: nil),
            manifest("track-2", kind: .music, subtitle: "Halflight", groupID: nil)
        ]

        let groups = DownloadGrouping.groups(from: manifests)
        #expect(groups.count == 1)
        #expect(groups.first?.title == "Halflight")
    }

    @Test("Audiobooks never group, even when two books share a subtitle")
    func audiobooksNeverGroup() {
        let manifests = [
            manifest("book-1", kind: .audiobook, title: "The Long Corridor", subtitle: "Wren Aldous"),
            manifest("book-2", kind: .audiobook, title: "Salt and Circuit", subtitle: "Wren Aldous")
        ]

        let groups = DownloadGrouping.groups(from: manifests)

        #expect(groups.count == 2)
        #expect(groups.allSatisfy { $0.manifests.count == 1 })
    }

    @Test("Groups sort newest-first, by their most recently completed manifest")
    func groupsSortNewestFirst() {
        let manifests = [
            manifest(
                "show-1", kind: .podcast, subID: "ep-1", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 1)
            ),
            manifest(
                "show-2", kind: .podcast, subID: "ep-1", subtitle: "Long Wave",
                completedAt: Date(timeIntervalSince1970: 2)
            )
        ]

        let groups = DownloadGrouping.groups(from: manifests)
        #expect(groups.map(\.title) == ["Long Wave", "Field Notes"])
    }

    @Test("Within a group, episodes sort newest-first too")
    func manifestsWithinAGroupSortNewestFirst() {
        let manifests = [
            manifest(
                "show-1", kind: .podcast, subID: "ep-1", title: "Old", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 1)
            ),
            manifest(
                "show-1", kind: .podcast, subID: "ep-2", title: "New", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 2)
            )
        ]

        let group = DownloadGrouping.groups(from: manifests).first
        #expect(group?.manifests.map(\.title) == ["New", "Old"])
    }

    @Test("A group's artwork is its newest manifest's captured cover")
    func groupArtworkFromNewestManifest() {
        let url = URL(string: "https://example.test/cover.jpg")!
        let manifests = [
            manifest(
                "show-1", kind: .podcast, subID: "ep-1", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 1), artworkURL: nil
            ),
            manifest(
                "show-1", kind: .podcast, subID: "ep-2", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 2), artworkURL: url
            )
        ]

        #expect(DownloadGrouping.groups(from: manifests).first?.artworkURL == url)
    }

    @Test("An album group orders by track position, not by when each track happened to finish")
    func albumGroupOrdersByTrackPosition() {
        // The bug this pins: album downloads are queued in the right order
        // but run concurrently, so `completedAt` — what this used to sort
        // by — reflects whichever file the network finished first, not the
        // album's actual track order. A 36-track download of "Good Guy with
        // a Gun!" showed "The Other Side" and "Finale", both closing
        // numbers, first — this is that bug in miniature.
        // Completion order is deliberately the *reverse* of track order —
        // matching completion order to track order by coincidence would let
        // this test pass under the old date-only sort too, which is exactly
        // the false confidence this codebase's own testing culture warns
        // against.
        let manifests = [
            manifest(
                "t3", kind: .music, title: "Finale",
                completedAt: Date(timeIntervalSince1970: 3), groupID: "album-1", groupTitle: "The Album",
                groupIndex: 2
            ),
            manifest(
                "t1", kind: .music, title: "Overture",
                completedAt: Date(timeIntervalSince1970: 1), groupID: "album-1", groupTitle: "The Album",
                groupIndex: 0
            ),
            manifest(
                "t2", kind: .music, title: "The Ballad",
                completedAt: Date(timeIntervalSince1970: 2), groupID: "album-1", groupTitle: "The Album",
                groupIndex: 1
            )
        ]

        let group = DownloadGrouping.groups(from: manifests).first

        #expect(group?.manifests.map(\.title) == ["Overture", "The Ballad", "Finale"])
    }

    @Test("A show's episodes still sort newest-first, unaffected by track-position ordering")
    func showGroupStillSortsByDate() {
        // Only `.album` groups gained a new sort. An episode has no analogous
        // position to sort by, and newest-first is the ordering that already
        // made sense for a podcast — this guards against the album fix
        // spreading somewhere it does not belong.
        let manifests = [
            manifest(
                "show-1", kind: .podcast, subID: "ep-1", title: "Old", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 1)
            ),
            manifest(
                "show-1", kind: .podcast, subID: "ep-2", title: "New", subtitle: "Field Notes",
                completedAt: Date(timeIntervalSince1970: 2)
            )
        ]

        let group = DownloadGrouping.groups(from: manifests).first
        #expect(group?.manifests.map(\.title) == ["New", "Old"])
    }

    @Test("A group's downloaded bytes sums every manifest in it")
    func groupSumsDownloadedBytes() {
        let manifests = [
            manifest("show-1", kind: .podcast, subID: "ep-1", subtitle: "Field Notes", downloadedBytes: 1_000),
            manifest("show-1", kind: .podcast, subID: "ep-2", subtitle: "Field Notes", downloadedBytes: 2_500)
        ]

        #expect(DownloadGrouping.groups(from: manifests).first?.downloadedBytes == 3_500)
    }
}
