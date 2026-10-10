import Foundation
import ImageIO
import Testing
@testable import QuietCastCore

/// The library the App Store screenshots are taken of.
///
/// It is debug tooling, and a screenshot run that fails half way through a
/// language is an afternoon lost, so these check what a tour leans on: every
/// question the screens ask has an answer, every cover draws, and everything
/// playable plays a real file.
@Suite("The showcase library answers everything the screens ask")
struct ShowcaseTests {

    private func server(_ kind: ServerKind) -> ShowcaseServer {
        ShowcaseServer(descriptor: ServerDescriptor(
            id: kind == .navidrome ? Showcase.musicServerID : Showcase.booksServerID,
            kind: kind,
            displayName: "Showcase",
            baseURL: URL(fileURLWithPath: "/"),
            username: "listener"
        ))
    }

    @Test("Every browse target answers, and the lists the screens open on are not empty")
    func everyTargetAnswers() async throws {
        let music = server(.navidrome)
        let books = server(.audiobookshelf)

        let albums = try await music.browse(BrowseRequest(target: .recentlyAdded(kind: .music)))
        #expect(albums.entries.count == ShowcaseLibrary.albums.count)
        let firstAlbum = try #require(albums.entries.first)
        #expect(try await music.browse(BrowseRequest(target: .album(id: firstAlbum.id.remoteID))).entries.isEmpty == false)
        #expect(try await music.browse(BrowseRequest(target: .artists)).entries.isEmpty == false)
        #expect(try await music.browse(BrowseRequest(target: .playlists)).entries.count == ShowcaseLibrary.playlists.count)
        #expect(try await music.browse(BrowseRequest(target: .playlist(id: "pl-1"))).entries.count
            == ShowcaseLibrary.playlists[0].tracks.count)
        #expect(try await music.browse(BrowseRequest(target: .favourites(kind: .music))).entries.isEmpty == false)

        #expect(try await books.browse(BrowseRequest(target: .recentlyAdded(kind: .audiobook))).entries.count
            == ShowcaseLibrary.books.count)
        #expect(try await books.browse(BrowseRequest(target: .authors)).entries.isEmpty == false)
        #expect(try await books.browse(BrowseRequest(target: .series)).entries.count == 1)
        #expect(try await books.browse(BrowseRequest(target: .seriesBooks(id: "se-1"))).entries.count == 3)
        #expect(try await books.browse(BrowseRequest(target: .inProgress(kind: .audiobook))).entries.count == 1)
        #expect(try await books.browse(BrowseRequest(target: .recentlyAdded(kind: .podcast))).entries.count
            == ShowcaseLibrary.shows.count)
        #expect(try await books.browse(BrowseRequest(target: .podcast(id: "sh-1"))).entries.isEmpty == false)
        #expect(try await books.browse(BrowseRequest(target: .latestEpisodes)).entries.isEmpty == false)
    }

    @Test("A page is a page: offset and limit are honoured")
    func paging() async throws {
        let music = server(.navidrome)
        let first = try await music.browse(BrowseRequest(target: .recentlyAdded(kind: .music), offset: 0, limit: 5))
        let second = try await music.browse(BrowseRequest(target: .recentlyAdded(kind: .music), offset: 5, limit: 5))
        #expect(first.entries.count == 5)
        #expect(first.hasMore)
        #expect(Set(first.entries.map(\.id)).isDisjoint(with: second.entries.map(\.id)))
    }

    /// The covers are what the pictures are of, and the drawing code is the
    /// part with the most ways to fail quietly: a font that is missing, a
    /// title that never fits. A PNG that decodes is the check.
    @Test("Every cover draws, and decodes as a picture")
    func everyCoverDraws() async throws {
        let music = server(.navidrome)
        let books = server(.audiobookshelf)
        var ids: [(ShowcaseServer, MediaID)] = []
        for album in ShowcaseLibrary.albums {
            ids.append((music, MediaID(serverID: Showcase.musicServerID, kind: .music, remoteID: album.id)))
            ids.append((music, MediaID(serverID: Showcase.musicServerID, kind: .music, remoteID: album.artistID)))
        }
        for playlist in ShowcaseLibrary.playlists {
            ids.append((music, MediaID(serverID: Showcase.musicServerID, kind: .music, remoteID: playlist.id)))
        }
        for book in ShowcaseLibrary.books {
            ids.append((books, MediaID(serverID: Showcase.booksServerID, kind: .audiobook, remoteID: book.id)))
            ids.append((books, MediaID(serverID: Showcase.booksServerID, kind: .audiobook, remoteID: book.authorID)))
        }
        for show in ShowcaseLibrary.shows {
            ids.append((books, MediaID(serverID: Showcase.booksServerID, kind: .podcast, remoteID: show.id)))
        }

        for (server, id) in ids {
            let url = try await server.artworkURL(for: id, size: 600)
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            #expect(image?.width == 1_000, "\(id.remoteID) did not draw")
        }
    }

    @Test("Everything playable resolves to a file that exists, as long as it says it is")
    func everythingPlays() async throws {
        let music = server(.navidrome)
        let books = server(.audiobookshelf)

        let track = try await music.playbackItem(for: MediaID(
            serverID: Showcase.musicServerID, kind: .music, remoteID: "al-1/1"
        ))
        let book = try await books.playbackItem(for: MediaID(
            serverID: Showcase.booksServerID, kind: .audiobook, remoteID: "bk-1"
        ))
        let episode = try await books.playbackItem(for: MediaID(
            serverID: Showcase.booksServerID, kind: .podcast, remoteID: "sh-1", subID: "ep-2"
        ))

        for item in [track, book, episode] {
            let first = try #require(item.timeline.parts.first)
            #expect(FileManager.default.fileExists(atPath: first.source.url.path), "\(item.title) has no file")
            #expect(abs(item.timeline.duration - (item.duration ?? 0)) < 1, "\(item.title) disagrees with itself")
        }
        // A book is files, one a chapter, as on a real server.
        #expect(book.timeline.parts.count == book.chapters.count)
        #expect(try await music.lyrics(for: track.id) != nil)
    }

    /// Home's Continue listening is built from these, before anything has
    /// been played.
    @Test("A book and an episode are part way through")
    func somethingIsInProgress() async throws {
        let progress = try await server(.audiobookshelf).fetchProgress(since: nil)
        #expect(progress.contains { $0.id.kind == .audiobook && !$0.isFinished && $0.position > 0 })
        #expect(progress.contains { $0.id.kind == .podcast && !$0.isFinished && $0.position > 0 })
        #expect(try await server(.navidrome).fetchProgress(since: nil).isEmpty)
    }

    @Test("A silent file is the length it says, in the format it says")
    func silence() {
        let data = ShowcaseAudio.wav(seconds: 3)
        #expect(data.count == 44 + 3 * 2_000)
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF")
        #expect(data.last == 128)
    }
}
