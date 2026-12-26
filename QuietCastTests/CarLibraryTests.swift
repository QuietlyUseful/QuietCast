import Foundation
import Testing
@testable import QuietCastCore

/// What both cars list and play (`CarLibrary`), over the showcase library:
/// real albums, books and shows, with no network.
@Suite("The car's library")
@MainActor
struct CarLibraryTests {

    private func makeLibrary(pro owned: Bool, connected: Bool = true) async -> (CarLibrary, AppServices, URL) {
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
        if connected { await servers.connectAll() }
        return (CarLibrary(services: services), services, root)
    }

    private func soon(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - §3.109: a server that is not answering

    /// The developer's iPhone in aeroplane mode, 2026-12-26: a car connected
    /// and Resume listed what was on the phone and said nothing else. With
    /// no signal a connection does not fail, it waits, so there was no
    /// failure to draw either.
    @Test("Resume says the server cannot be reached once it has gone unanswered, and stops when it answers")
    func resumeSaysTheServerIsNotAnswering() async throws {
        let (library, services, root) = await makeLibrary(pro: true, connected: false)
        defer { library.stopWatchingServers(); try? FileManager.default.removeItem(at: root) }
        try #require(services.servers.hasServerNotAnswering, "setup: the servers have already answered")
        library.serverPatience = .milliseconds(150)
        var changes = 0
        library.onServerLineChanged = { changes += 1 }

        library.watchServers()
        #expect(library.resumeFootnote == nil, "said before the server had been given any time")
        #expect(await soon { library.resumeFootnote == AppServices.couldNotReachServer }, "nothing was said of a server that never answered")
        #expect(changes == 1)

        await services.servers.connectAll()
        try #require(!services.servers.hasServerNotAnswering, "setup: the showcase servers did not connect")
        #expect(await soon { library.resumeFootnote == nil }, "still said after the server answered")
        #expect(changes == 2, "the line changed \(changes) times for one outage")
    }

    @Test("A server that answers in good time is never called unreachable")
    func anOrdinaryConnectionShowsNoLine() async throws {
        let (library, services, root) = await makeLibrary(pro: true, connected: false)
        defer { library.stopWatchingServers(); try? FileManager.default.removeItem(at: root) }
        library.serverPatience = .milliseconds(300)
        var changes = 0
        library.onServerLineChanged = { changes += 1 }

        library.watchServers()
        await services.servers.connectAll()
        try await Task.sleep(for: .milliseconds(600))
        #expect(changes == 0, "a connection that took no time at all was announced")
        #expect(library.resumeFootnote == nil)
    }

    /// One line, since it is a row to the car (`CarPlayContent.resumeLayout`).
    @Test("For a free listener the server's line takes the place of the one about the library, and gives it back")
    func theServerLineTakesTheOneLine() async throws {
        let (library, services, root) = await makeLibrary(pro: false, connected: false)
        defer { library.stopWatchingServers(); try? FileManager.default.removeItem(at: root) }
        library.serverPatience = .milliseconds(50)
        #expect(library.resumeFootnote == CarPlayContent.libraryLockedMessage)

        library.watchServers()
        #expect(await soon { library.resumeFootnote == AppServices.couldNotReachServer })
        await services.servers.connectAll()
        #expect(await soon { library.resumeFootnote == CarPlayContent.libraryLockedMessage }, "left saying \(library.resumeFootnote ?? "nothing")")

        // A car that has gone is told nothing more.
        library.stopWatchingServers()
        #expect(!library.saysServerUnreachable)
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

    /// §3.109. The car read Resume once, as it connected: an hour into a
    /// drive it still listed what had been heard to the end since, at the
    /// place it was when the engine started.
    @Test("Resume coming back on screen is what the phone has recorded since, with no server asked")
    func resumeAsKnownFollowsThePhone() async throws {
        let (library, services, root) = await makeLibrary(pro: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let books = await library.listing(for: .category(.books, .filter(.books))).rows.filter(\.isPlayable)
        try #require(books.count >= 3, "the showcase holds fewer than three books")
        let (first, second, third) = (books[0].id, books[1].id, books[2].id)

        // `record` answers before the position is kept.
        func heard(_ id: MediaID, _ position: TimeInterval) async {
            services.progress.record(id, position: position, duration: 3_600)
            _ = await services.progress.waitingToSend()
        }
        await heard(first, 600)
        await heard(second, 900)
        let connected = await library.refreshResume()
        #expect(Set(connected.rows.map(\.id)) == [first, second])

        // The drive: one heard to the end, one further on, one begun.
        await services.progress.setFinished(true, for: first, duration: 3_600)
        await heard(second, 2_400)
        await heard(third, 120)

        // What the car went on showing: the shelf as it was last rebuilt.
        #expect(library.resumeFromDevice().rows.contains { $0.id == first })

        let now = library.resumeAsKnown()
        #expect(!now.rows.contains { $0.id == first }, "something heard to the end is still offered")
        let moved = try #require(now.rows.first { $0.id == second })
        let before = try #require(connected.rows.first { $0.id == second }?.heard)
        #expect((moved.heard?.elapsed ?? 0) - before.elapsed >= 1_400, "still at the place it was when the car connected")
        // Begun this drive and never described by a server: not known yet,
        // and there once the servers answer.
        #expect(!now.rows.contains { $0.id == third })
        #expect(await library.refreshResume().rows.contains { $0.id == third })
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
