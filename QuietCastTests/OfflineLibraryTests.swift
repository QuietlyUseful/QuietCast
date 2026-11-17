import Foundation
import Testing
@testable import QuietCastCore

private let serverID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

private func makeID(_ remote: String, kind: MediaKind) -> MediaID {
    MediaID(serverID: serverID, kind: kind, remoteID: remote)
}

private func completedPart(_ index: Int = 0) -> DownloadPart {
    DownloadPart(index: index, startOffset: 0, duration: 60, fileName: "part-\(index).mp3", state: .completed)
}

private func manifest(
    _ remote: String,
    kind: MediaKind,
    title: String = "Some title",
    completed: Bool = true,
    completedAt: Date? = nil,
    pinnedAt: Date = Date(),
    artworkURL: URL? = nil,
    groupID: String? = nil,
    groupIndex: Int? = nil
) -> DownloadManifest {
    DownloadManifest(
        id: makeID(remote, kind: kind),
        title: title,
        parts: [completed
            ? completedPart()
            : DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3", state: .pending)
        ],
        pinnedAt: pinnedAt,
        completedAt: completedAt,
        artworkURL: artworkURL,
        groupID: groupID,
        groupIndex: groupIndex
    )
}

@Suite("Offline library")
struct OfflineLibraryTests {

    @Test("Only fully completed downloads are offered")
    func onlyCompletedDownloadsAppear() {
        // A `.partial` download stops part way through, and this screen has no
        // server left to fall back to for the rest of it — offering it here
        // would promise more than `offlineItem` can actually deliver.
        let manifests = [
            manifest("done", kind: .audiobook, completed: true),
            manifest("half", kind: .audiobook, completed: false)
        ]

        let shelves = OfflineLibrary.shelves(from: manifests)

        #expect(shelves.count == 1)
        #expect(shelves.first?.entries.map(\.id.remoteID) == ["done"])
    }

    @Test("Downloads are grouped by kind, one shelf each")
    func groupedByKind() {
        let manifests = [
            manifest("track-1", kind: .music),
            manifest("book-1", kind: .audiobook),
            manifest("episode-1", kind: .podcast)
        ]

        let shelves = OfflineLibrary.shelves(from: manifests)

        #expect(Set(shelves.map(\.kind)) == [.music, .audiobook, .podcast])
        #expect(shelves.allSatisfy { $0.entries.count == 1 })
    }

    @Test("A kind with nothing downloaded gets no shelf")
    func emptyKindsAreOmitted() {
        let shelves = OfflineLibrary.shelves(from: [manifest("track-1", kind: .music)])

        #expect(shelves.count == 1)
        #expect(shelves.first?.kind == .music)
    }

    @Test("Newest-completed download leads its shelf")
    func sortedNewestFirst() {
        let older = manifest("first", kind: .music, completedAt: Date(timeIntervalSince1970: 1))
        let newer = manifest("second", kind: .music, completedAt: Date(timeIntervalSince1970: 2))

        let shelves = OfflineLibrary.shelves(from: [older, newer])

        #expect(shelves.first?.entries.map(\.id.remoteID) == ["second", "first"])
    }

    @Test("Role maps by kind, since a download is always a leaf, never a container")
    func roleMapsByKind() {
        #expect(MediaKind.music.offlineRole == .track)
        #expect(MediaKind.audiobook.offlineRole == .book)
        #expect(MediaKind.podcast.offlineRole == .episode)
    }

    @Test("The entry carries the manifest's own artwork, not a server reference")
    func artworkIsCarriedDirectly() {
        // `.remote` would send this row straight back to a server that may not
        // answer; the manifest's own URL was captured at download time so the
        // row never has to ask.
        let url = URL(string: "https://example.test/cover.jpg")!
        let entries = OfflineLibrary.shelves(
            from: [manifest("track-1", kind: .music, artworkURL: url)]
        ).first?.entries

        #expect(entries?.first?.artwork == .url(url))
    }

    @Test("An entry with no captured artwork asks for none")
    func missingArtworkIsNone() {
        let entries = OfflineLibrary.shelves(
            from: [manifest("track-1", kind: .music, artworkURL: nil)]
        ).first?.entries

        // `== .none` on an `ArtworkRef?` resolves against `Optional.none`
        // (nil-ness), not `ArtworkRef.none` — the value here is
        // `.some(ArtworkRef.none)`, so the comparison has to unwrap first.
        let artwork = entries?.first?.artwork
        #expect(artwork == ArtworkRef.none)
    }

    // MARK: - Offline search

    @Test("Matches on title, case-insensitively")
    func searchMatchesTitle() {
        let manifests = [
            manifest("book-1", kind: .audiobook, title: "The Long Corridor"),
            manifest("book-2", kind: .audiobook, title: "A Faint Cold Fear")
        ]

        let shelves = OfflineLibrary.search("long corridor", in: manifests)

        #expect(shelves.count == 1)
        #expect(shelves.first?.entries.map(\.id.remoteID) == ["book-1"])
    }

    @Test("Matches on subtitle as well as title")
    func searchMatchesSubtitle() {
        let manifests = [manifest("book-1", kind: .audiobook, title: "The Long Corridor")]
        let withSubtitle = DownloadManifest(
            id: manifests[0].id,
            title: manifests[0].title,
            subtitle: "Wren Aldous",
            parts: manifests[0].parts
        )

        #expect(OfflineLibrary.search("aldous", in: [withSubtitle]).count == 1)
    }

    @Test("A query matching nothing returns no shelves")
    func searchWithNoMatches() {
        let manifests = [manifest("book-1", kind: .audiobook, title: "The Long Corridor")]
        #expect(OfflineLibrary.search("nonexistent", in: manifests).isEmpty)
    }

    @Test("An empty or whitespace-only query returns nothing rather than everything")
    func searchWithEmptyQuery() {
        let manifests = [manifest("book-1", kind: .audiobook, title: "The Long Corridor")]
        #expect(OfflineLibrary.search("", in: manifests).isEmpty)
        #expect(OfflineLibrary.search("   ", in: manifests).isEmpty)
    }

    @Test("A part-downloaded item is not offered, same as it isn't in shelves(from:)")
    func searchExcludesIncompleteDownloads() {
        let manifests = [manifest("book-1", kind: .audiobook, title: "The Long Corridor", completed: false)]
        #expect(OfflineLibrary.search("long corridor", in: manifests).isEmpty)
    }

    @Test("Matches across kinds are still grouped separately")
    func searchGroupsAcrossKinds() {
        let manifests = [
            manifest("track-1", kind: .music, title: "Halflight"),
            manifest("episode-1", kind: .podcast, title: "Halflight and other stories")
        ]

        let shelves = OfflineLibrary.search("halflight", in: manifests)

        #expect(Set(shelves.map(\.kind)) == [.music, .podcast])
    }

    // MARK: - Children of a specific album, offline

    @Test("An album's downloaded tracks come back in track order, not completion order")
    func childrenOrderByGroupIndex() {
        // The bug this pins: a fully downloaded album with no server
        // reachable used to have no offline listing at all — this is the
        // data `CollectionDetailView` falls back to. Ordering by
        // `groupIndex` rather than `completedAt` matters just as much: album
        // downloads finish in whatever order the network happens to land
        // them in, not the order they were queued.
        let manifests = [
            manifest("t3", kind: .music, title: "Finale", completedAt: Date(timeIntervalSince1970: 1), groupID: "album-1", groupIndex: 2),
            manifest("t1", kind: .music, title: "Overture", completedAt: Date(timeIntervalSince1970: 3), groupID: "album-1", groupIndex: 0),
            manifest("t2", kind: .music, title: "The Ballad", completedAt: Date(timeIntervalSince1970: 2), groupID: "album-1", groupIndex: 1)
        ]

        let children = OfflineLibrary.children(ofGroupID: "album-1", in: manifests)

        #expect(children.map(\.title) == ["Overture", "The Ballad", "Finale"])
    }

    @Test("Only this album's tracks come back, and only the completed ones")
    func childrenFiltersByGroupAndCompletion() {
        let manifests = [
            manifest("t1", kind: .music, title: "In this album", groupID: "album-1", groupIndex: 0),
            manifest("t2", kind: .music, title: "A different album", groupID: "album-2", groupIndex: 0),
            manifest("t3", kind: .music, title: "Still downloading", completed: false, groupID: "album-1", groupIndex: 1),
            manifest("t4", kind: .music, title: "No group at all", groupID: nil)
        ]

        let children = OfflineLibrary.children(ofGroupID: "album-1", in: manifests)

        #expect(children.map(\.title) == ["In this album"])
    }

    @Test("A manifest with no captured index falls to the end, after every numbered one")
    func childrenWithNoIndexSortLast() {
        let manifests = [
            manifest(
                "old", kind: .music, title: "Downloaded before track order was captured",
                completedAt: Date(timeIntervalSince1970: 1), groupID: "album-1", groupIndex: nil
            ),
            manifest("t1", kind: .music, title: "Track 2", completedAt: Date(timeIntervalSince1970: 2), groupID: "album-1", groupIndex: 1),
            manifest("t0", kind: .music, title: "Track 1", completedAt: Date(timeIntervalSince1970: 3), groupID: "album-1", groupIndex: 0)
        ]

        let children = OfflineLibrary.children(ofGroupID: "album-1", in: manifests)

        #expect(children.map(\.title) == ["Track 1", "Track 2", "Downloaded before track order was captured"])
    }

    @Test("A group with nothing downloaded returns an empty list, not nothing to distinguish from an error")
    func childrenEmptyWhenNothingMatches() {
        #expect(OfflineLibrary.children(ofGroupID: "album-1", in: []).isEmpty)
    }
}

/// What Library and Search show when no server answers, on both platforms.
@Suite("No server")
struct NoServerContentTests {

    @Test("Downloads come first, whatever is set up")
    func downloadsFirst() {
        let manifests = [manifest("done", kind: .music)]
        #expect(NoServerContent(manifests: manifests, hasAnyServer: true) == .downloads)
        #expect(NoServerContent(manifests: manifests, hasAnyServer: false) == .downloads)
    }

    @Test("A server that is set up and silent is not 'nothing connected'")
    func unreachableIsNotNothingConnected() {
        #expect(NoServerContent(manifests: [], hasAnyServer: true) == .unreachable)
        #expect(NoServerContent(manifests: [], hasAnyServer: false) == .nothingConnected)
    }

    @Test("A download part way through is not something to offer")
    func partialIsNotOffered() {
        let manifests = [manifest("half", kind: .audiobook, completed: false)]
        #expect(NoServerContent(manifests: manifests, hasAnyServer: true) == .unreachable)
    }

    @Test("Search with no server searches the downloads")
    func offlineSearch() {
        let manifests = [manifest("ferry", kind: .music, title: "First Ferry")]
        func state(_ query: String) -> OfflineSearchState {
            OfflineSearchState(query: query, manifests: manifests, hasAnyServer: true)
        }
        #expect(state("") == .ready)
        #expect(state("  ") == .ready)
        #expect(state("f") == .tooShort, "below SearchStore.minimumLength, as a server search is")
        #expect(state("ferry") == .found)
        #expect(state("harbour") == .nothingFound)
        #expect(OfflineSearchState(query: "", manifests: [], hasAnyServer: true) == .unreachable)
        #expect(OfflineSearchState(query: "", manifests: [], hasAnyServer: false) == .nothingConnected)
    }
}
