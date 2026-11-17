import Foundation
import Testing
@testable import QuietCastCore

struct EntryTapTests {
    private let server = UUID()

    private func entry(_ role: MediaEntry.Role, kind: MediaKind = .music, subID: String? = nil) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: "show", subID: subID),
            role: role,
            title: "Episode 12",
            subtitle: "The Show"
        )
    }

    @Test(arguments: [EntryTap.Context.browsing, .searching])
    func aTrackPlays(context: EntryTap.Context) {
        #expect(entry(.track).tap(in: context) == .play)
    }

    /// Playable, and still opened: see `EntryTap`.
    @Test(arguments: [EntryTap.Context.browsing, .searching])
    func aBookOpensItself(context: EntryTap.Context) {
        let book = entry(.book, kind: .audiobook)
        #expect(book.isPlayable)
        #expect(book.tap(in: context) == .open(book))
    }

    @Test(arguments: [MediaEntry.Role.album, .artist, .playlist, .podcast, .author, .series])
    func aContainerOpensItself(role: MediaEntry.Role) {
        let container = entry(role)
        #expect(container.tap(in: .browsing) == .open(container))
        #expect(container.tap(in: .searching) == .open(container))
    }

    @Test
    func anEpisodeOpensItsShowWhenBrowsing() throws {
        let episode = entry(.episode, kind: .podcast, subID: "ep12")
        guard case let .open(show) = episode.tap(in: .browsing) else {
            Issue.record("An episode in a browsed list should open its show")
            return
        }
        #expect(show.role == .podcast)
        #expect(show.id == MediaID(serverID: server, kind: .podcast, remoteID: "show"))
        #expect(show.title == "The Show")
    }

    @Test
    func anEpisodePlaysFromSearch() {
        #expect(entry(.episode, kind: .podcast, subID: "ep12").tap(in: .searching) == .play)
    }
}
