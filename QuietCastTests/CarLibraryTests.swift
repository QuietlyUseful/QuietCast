import Foundation
import Testing
@testable import QuietCastCore

/// What both cars list and play (`CarLibrary`), over the showcase library:
/// real albums, books and shows, with no network.
@Suite("The car's library")
@MainActor
struct CarLibraryTests {

    private func makeLibrary(pro owned: Bool) async -> (CarLibrary, AppServices, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-car-\(UUID().uuidString)")
        let pro = ProStore(
            purchases: FakePurchases(owned: owned),
            defaults: TestDefaults.named("quietcast.tests.car.\(UUID().uuidString)")
        )
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.car.\(UUID().uuidString)"
        )
        let servers = Showcase.makeServers().servers
        let services = AppServices(
            servers: servers,
            player: TestPlayback.controller(),
            progress: ProgressCoordinator(store: ProgressStore(directory: root)),
            downloads: manager,
            listening: ListeningSettings(defaults: TestDefaults.named(UUID().uuidString)),
            lastPlayed: PlaybackSnapshotStore(directory: root),
            pro: pro
        )
        await pro.start()
        await servers.connectAll()
        return (CarLibrary(services: services), services, root)
    }

    @Test("Every screen's id comes back as the same screen; anything else is nil")
    func nodeIDsRoundTrip() {
        let media = MediaID(serverID: UUID(), kind: .music, remoteID: "al:1|odd\\id")
        let nodes: [CarLibrary.Node] = [
            .tab(.resume), .tab(.music),
            .category(.books, .downloaded), .category(.music, .filter(.albums)),
            .container(media, in: .music), .collection(media, in: .podcasts)
        ]
        for node in nodes {
            #expect(CarLibrary.Node(id: node.id) == node, "\(node.id)")
        }
        for junk in ["", "tab", "tab:nowhere", "category:music:nothing", "container:music:", "shelf:music:x"] {
            #expect(CarLibrary.Node(id: junk) == nil, "\(junk)")
        }
    }

    @Test("A free listener's car offers no library; Pro's offers each kind")
    func tabsFollowPro() async {
        let (free, _, freeRoot) = await makeLibrary(pro: false)
        defer { try? FileManager.default.removeItem(at: freeRoot) }
        #expect(free.tabs(limit: 4).allSatisfy { $0 == .resume })
        #expect(free.resumeFootnote == CarPlayContent.libraryLockedMessage)

        let (owned, _, ownedRoot) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: ownedRoot) }
        #expect(owned.tabs(limit: 4).filter { $0 != .resume } == [.books, .podcasts, .music])
        #expect(owned.resumeFootnote == nil)
    }

    @Test("A category lists the server's rows; an album opens with Play all and Shuffle over every track")
    func categoryThenAlbum() async throws {
        let (library, _, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let albums = await library.listing(for: .category(.music, .filter(.albums)))
        #expect(albums.isReachable)
        let first = try #require(albums.rows.first)
        #expect(!first.isPlayable, "an album opens")
        let node = try #require(library.node(opening: first, in: .music))
        #expect(node == .container(first.id, in: .music))

        let album = await library.listing(for: node)
        #expect(!album.rows.isEmpty)
        #expect(album.actions == [.playAll, .shuffle])
        #expect(album.actionEntries.count >= album.rows.count, "the actions play the whole album")
    }

    // MARK: - The redesign (1.3 F7)

    @Test("An album opens under its own cover and name; an artist, a shelf of albums, has no header")
    func collectionsCarryAHeader() async throws {
        let (library, _, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let albums = await library.listing(for: .category(.music, .filter(.albums)))
        let album = try #require(albums.rows.first)
        let opened = await library.listing(for: .container(album.id, in: .music))
        let header = try #require(opened.header)
        #expect(header.title == album.title)
        #expect(header.id == album.id)
        #expect(header.subtitle?.contains("\(opened.actionEntries.count)") == true, "\(header.subtitle ?? "nil") does not count the tracks")

        let artists = await library.listing(for: .category(.music, .filter(.artists)))
        let artist = try #require(artists.rows.first)
        #expect(await library.listing(for: .container(artist.id, in: .music)).header == nil)
        #expect(albums.header == nil, "a category is not a collection")
    }

    @Test("Each browse tab has a shelf of covers, and choosing from it does what its category would")
    func tabsHaveAShelf() async throws {
        let (library, services, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for tab in [CarPlayTab.music, .books, .podcasts] {
            let shelf = try #require(await library.shelf(for: tab), "\(tab) has no shelf")
            #expect(!shelf.rows.isEmpty && shelf.rows.count <= CarPlayContent.maximumShelfItems)
            #expect(!shelf.title.isEmpty)
        }
        #expect(await library.shelf(for: .resume) == nil)

        // An album on the shelf opens; a book on the shelf plays.
        let music = try #require(await library.shelf(for: .music))
        let album = try #require(music.rows.first)
        #expect(!album.isPlayable)
        #expect(library.node(opening: album, in: .music) == .container(album.id, in: .music))

        let books = try #require(await library.shelf(for: .books))
        let book = try #require(books.rows.first { $0.isPlayable })
        #expect(await library.play(book.id))
        #expect(services.player.item?.id == book.id)
    }

    @Test("Downloaded with nothing on the device says so, and works with no server")
    func downloadedWithNothing() async {
        let (library, _, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = await library.listing(for: .category(.music, .downloaded))
        #expect(listing.rows.isEmpty)
        #expect(listing.isReachable)
        #expect(listing.emptyMessage(for: .downloads) == CarPlayTab.downloads.emptyMessage)
    }

    @Test("A category whose server is gone says it cannot reach it, not that the library is empty")
    func unreachableCategory() async {
        let (library, services, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for connection in services.servers.connections { services.servers.remove(id: connection.id) }
        let listing = await library.listing(for: .category(.music, .filter(.albums)))
        #expect(!listing.isReachable)
        #expect(listing.emptyMessage(for: .music) == CarPlayContent.placeholderMessage(for: .music, isLoading: false, isReachable: false))
    }

    @Test("Choosing a track plays it")
    func playsATrack() async throws {
        let (library, services, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let albums = await library.listing(for: .category(.music, .filter(.albums)))
        let first = try #require(albums.rows.first)
        let node = try #require(library.node(opening: first, in: .music))
        let album = await library.listing(for: node)
        let track = try #require(album.rows.filter(\.isPlayable).first)
        #expect(await library.play(track.id))
        #expect(services.player.queue.current?.id == track.id)
        // The album from there, not the track then silence.
        #expect(services.player.queue.entries.count == album.actionEntries.filter(\.isPlayable).count)
        #expect(services.player.queue.entries.count > 1)
    }

    @Test("A search lists the matches; a spoken name plays the best of them")
    func searchAndPlayByName() async throws {
        let (library, services, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let found = await library.search("harbour")
        #expect(found.rows.contains { $0.title == "Harbour Lights" })

        #expect(await services.play(named: "treasure island"))
        let current = try #require(services.player.queue.current)
        #expect(current.title.localizedCaseInsensitiveContains("Treasure Island") || current.id.kind == .audiobook)
        #expect(await services.play(named: "no such thing anywhere") == false)
    }
}
