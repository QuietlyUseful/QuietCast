import Foundation
import Testing
@testable import QuietCastCore

/// How search results are arranged (developer's screenshots, 2026-09-27: one
/// long "Music" list mixing artists, albums and songs, and a cast reading
/// "0 albums").
struct SearchLayoutTests {

    private let server = UUID()

    private func entry(_ title: String, _ role: MediaEntry.Role, subtitle: String? = nil, kind: MediaKind = .music) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: title),
            role: role,
            title: title,
            subtitle: subtitle
        )
    }

    /// The server's order for "Schmigadoon", as the developer's screen showed it.
    private var schmigadoon: [MediaEntry] {
        [
            entry("The Cast of Schmigadoon!", .artist, subtitle: "0 albums"),
            entry("The Cast of Schmigadoon! Season 2", .artist, subtitle: "1 album"),
            entry("Schmigadoon! (Original Broadway Cast Recording)", .album, subtitle: "Cinco Paul"),
            entry("Schmigadoon! Season 2 (Apple TV+ Original Series Soundtrack)", .album, subtitle: "The Cast of Schmigadoon! Season 2"),
            entry("Schmigadoon!", .track, subtitle: "The Cast of Schmigadoon!"),
            entry("Corn Puddin'", .track, subtitle: "The Cast of Schmigadoon!")
        ]
    }

    @Test("Results group by what they are, in a fixed order")
    func groupsByKindOfThing() {
        let layout = SearchLayout.arrange(schmigadoon, query: "Schmigadoon")
        #expect(layout.sections.map(\.group) == [.artists, .albums, .songs])
    }

    @Test("An exact title is the top result, and is not repeated in its group")
    func exactTitleIsTheTopResult() {
        // "Schmigadoon" matches the song titled "Schmigadoon!" exactly once
        // punctuation is set aside; everything else only starts with it.
        let layout = SearchLayout.arrange(schmigadoon, query: "Schmigadoon")
        #expect(layout.topResult?.title == "Schmigadoon!")
        #expect(layout.sections.first { $0.group == .songs }?.entries.map(\.title) == ["Corn Puddin'"])
    }

    @Test("Between equal matches the one that opens onto more wins")
    func containerBeatsItsSongOnATie() {
        let layout = SearchLayout.arrange(
            [entry("Frozen", .track, subtitle: "Idina Menzel"), entry("Frozen", .album, subtitle: "Various Artists")],
            query: "frozen"
        )
        #expect(layout.topResult?.role == .album)
    }

    @Test("No top result is invented from a weak match")
    func weakMatchesHaveNoTopResult() {
        // "otter" is inside "Harry Potter" but starts no word of it.
        let layout = SearchLayout.arrange([entry("Harry Potter Jazz Variations", .track)], query: "otter")
        #expect(layout.topResult == nil)
        #expect(layout.sections.map(\.group) == [.songs])
    }

    @Test("Better matches rise within a group; the server's order breaks ties")
    func bestFirstWithinAGroup() {
        let layout = SearchLayout.arrange(
            [
                entry("Hedwig's Theme (From Harry Potter)", .track),
                entry("Harry's Wondrous World", .track),
                entry("Harry Potter Jazz Variations", .track)
            ],
            query: "harry potter"
        )
        #expect(layout.topResult?.title == "Harry Potter Jazz Variations")
        #expect(layout.sections.first?.entries.map(\.title) == ["Hedwig's Theme (From Harry Potter)", "Harry's Wondrous World"])
    }

    @Test("Each row says what it is, and an artist never reads 0 albums")
    func detailNamesTheType() {
        let artist = SearchLayout.detail(for: schmigadoon[0])
        #expect(!artist.contains("0"), "Navidrome's album count excludes albums the artist only appears on")
        #expect(artist == SearchLayout.typeLabel(for: .artist))
        #expect(SearchLayout.detail(for: schmigadoon[2]) == "\(SearchLayout.typeLabel(for: .album)) · Cinco Paul")
    }

    @Test("Matching ignores case, accents and punctuation")
    func normalisation() {
        #expect(SearchLayout.score("Café del Mar!", "cafe del mar") == SearchLayout.MatchScore.exact.rawValue)
        #expect(SearchLayout.score("Schmigadoon! (Cast)", "schmigadoon") == SearchLayout.MatchScore.prefix.rawValue)
    }
}
