import Foundation
import Testing
@testable import QuietCastCore

/// A server with a home address and another for everywhere else (1.4).
///
/// The report this answers is the one real request the project has had
/// (public issue #1, 2026-12-11): a listener with a LAN address and a remote
/// one edited the address by hand on leaving the house, which broke what was
/// playing and the car. The rules here: one live server object whichever
/// address it is on, the home one used whenever the server answers there,
/// asked with no sign-in, and the id never moving.
private final class RouteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: ServerRoute
    private(set) var follows = 0
    init(_ route: ServerRoute) { held = route }
    var route: ServerRoute {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue; follows += 1 } }
    }
}

private actor TwoDoorServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    nonisolated let box: RouteBox
    nonisolated var route: ServerRoute { box.route }
    nonisolated func follow(_ route: ServerRoute) { box.route = route }

    /// The address each sign-in went to.
    private(set) var authenticatedAt: [URL] = []

    init(descriptor: ServerDescriptor) {
        self.descriptor = descriptor
        box = RouteBox(ServerRoute(descriptor))
    }

    var capabilities: ServerCapabilities { get async { .navidrome() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws { authenticatedAt.append(route.active) }
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: route.active)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: route.active)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { route.active }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

/// What the home address says, and how often it was asked.
private final class Door: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [URL: AddressProbe.Answer] = [:]
    private var log: [URL] = []
    func set(_ answer: AddressProbe.Answer, at url: URL) { lock.withLock { answers[url] = answer } }
    var asked: [URL] { lock.withLock { log } }
    func ask(_ url: URL) -> AddressProbe.Answer {
        lock.withLock {
            log.append(url)
            return answers[url] ?? .nothing
        }
    }
}

private let main = URL(string: "https://music.example.test")!
private let home = URL(string: "http://192.168.1.10:4533")!

@Suite("A server with two addresses")
@MainActor
struct ServerAddressesTests {

    private func descriptor(home: URL? = home) -> ServerDescriptor {
        ServerDescriptor(kind: .navidrome, displayName: "Test", baseURL: main, username: "jacob", homeURL: home)
    }

    private struct Fixture {
        let store: ServerStore
        let door: Door
        let defaults: any KeyValueStore
        let credentials: InMemoryCredentialStore
    }

    private func makeStore(
        defaults: (any KeyValueStore)? = nil,
        credentials: InMemoryCredentialStore = InMemoryCredentialStore(),
        door: Door = Door()
    ) -> Fixture {
        let defaults = defaults ?? TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.askHome = { url, _, _ in door.ask(url) }
        store.serverFactory = { descriptor, _, _ in TwoDoorServer(descriptor: descriptor) }
        return Fixture(store: store, door: door, defaults: defaults, credentials: credentials)
    }

    /// A store with one saved, live server.
    private func saved(_ descriptor: ServerDescriptor, door: Door = Door()) async throws -> (Fixture, TwoDoorServer) {
        let fixture = makeStore(door: door)
        let server = TwoDoorServer(descriptor: descriptor)
        try await server.authenticate()
        try await fixture.store.commit(.init(descriptor: descriptor, libraries: [], server: server))
        return (fixture, server)
    }

    // MARK: - What is saved

    @Test("A server list saved before 1.4 still reads, and a home address survives being saved")
    func descriptorsDecode() throws {
        let old = """
        [{"id":"5B3F2C1A-0000-4000-8000-000000000001","kind":"navidrome","displayName":"Home",
          "baseURL":"https://music.example.test","username":"jacob","addedAt":0}]
        """
        let read = try JSONDecoder().decode([ServerDescriptor].self, from: Data(old.utf8))
        #expect(read.count == 1)
        #expect(read.first?.homeURL == nil)
        #expect(read.first?.addresses == [main])

        var with = try #require(read.first)
        with.homeURL = home
        with.homePinnedCertificateSHA256 = "AA"
        let again = try JSONDecoder().decode(ServerDescriptor.self, from: JSONEncoder().encode(with))
        #expect(again == with)
        #expect(again.addresses == [home, main], "the home address is preferred, so it is first")
    }

    @Test("Each address has its own pin, and neither is applied to the other")
    func pins() throws {
        var descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "T", baseURL: main, username: "j",
            pinnedCertificateSHA256: "MAIN", homeURL: URL(string: "https://nas.local:8443")!,
            homePinnedCertificateSHA256: "HOME"
        )
        let mainScope = try #require(PinScope(url: main))
        let homeScope = try #require(PinScope(host: "nas.local", port: 8443) as PinScope?)
        #expect(descriptor.pins == [mainScope: "MAIN", homeScope: "HOME"])
        #expect(PinnedHosts.pins(for: [descriptor]) == [mainScope: "MAIN", homeScope: "HOME"])

        descriptor.homePinnedCertificateSHA256 = nil
        #expect(descriptor.pins == [mainScope: "MAIN"], "a main pin is not lent to the home address")
    }

    // MARK: - Moving an address

    @Test("A URL moves between a server's addresses with its path and its query, and nothing else moves")
    func rebase() throws {
        let stream = URL(string: "http://192.168.1.10:4533/rest/stream.view?id=tr-1&u=jacob&t=abc&s=xyz")!
        let moved = try #require(ServerOrigin.rebase(stream, from: home, to: main))
        #expect(moved.absoluteString == "https://music.example.test/rest/stream.view?id=tr-1&u=jacob&t=abc&s=xyz")

        // A server under a path, on both sides.
        let underPath = URL(string: "https://home.example.test/abs")!
        let other = URL(string: "http://10.0.0.5:13378")!
        let cover = URL(string: "https://home.example.test/abs/api/items/li_1/cover?width=600")!
        #expect(ServerOrigin.rebase(cover, from: underPath, to: other)?.absoluteString
            == "http://10.0.0.5:13378/api/items/li_1/cover?width=600")
        #expect(ServerOrigin.rebase(URL(string: "http://10.0.0.5:13378/api/items/li_1/cover")!, from: other, to: underPath)?
            .absoluteString == "https://home.example.test/abs/api/items/li_1/cover")

        // Not under the address it is said to be moving from.
        #expect(ServerOrigin.rebase(URL(string: "https://elsewhere.example.test/rest/x")!, from: home, to: main) == nil)
        #expect(ServerOrigin.rebase(URL(string: "http://192.168.1.10:9999/rest/x")!, from: home, to: main) == nil,
                "another port is another server")
        #expect(ServerOrigin.rebase(URL(string: "https://home.example.test/absolutely/x")!, from: underPath, to: other) == nil,
                "a path that only begins with the same letters is not under it")
    }

    @Test("A route moves its own server's URLs to the address in use, and no other's")
    func routeRebases() throws {
        let away = ServerRoute(descriptor())
        #expect(away.active == main)
        #expect(!away.isAtHome)
        let cover = URL(string: "http://192.168.1.10:4533/rest/getCoverArt.view?id=al-1")!
        #expect(away.rebased(cover)?.absoluteString == "https://music.example.test/rest/getCoverArt.view?id=al-1")
        #expect(away.rebased(URL(string: "https://music.example.test/rest/x")!)?.absoluteString == "https://music.example.test/rest/x")
        #expect(away.rebased(URL(string: "https://other.example.test/rest/x")!) == nil)

        let atHome = ServerRoute(descriptor(), active: home)
        #expect(atHome.isAtHome)
        #expect(atHome.rebased(URL(string: "https://music.example.test/rest/x?id=1")!)?.absoluteString
            == "http://192.168.1.10:4533/rest/x?id=1")

        // A route never leaves the server it was made for.
        #expect(ServerRoute(descriptor(), active: URL(string: "https://evil.example.test")!).active == main)
        #expect(!ServerRoute(descriptor(home: nil)).isAtHome)
    }

    @Test("A server's client builds its URLs at whichever address it has been told to use")
    func clientFollowsItsRoute() throws {
        let descriptor = descriptor()
        let client = ServerHTTPClient(descriptor: descriptor)
        #expect(try client.url(path: "rest/ping.view").absoluteString == "https://music.example.test/rest/ping.view")
        client.follow(ServerRoute(descriptor, active: home))
        #expect(try client.url(path: "rest/ping.view").absoluteString == "http://192.168.1.10:4533/rest/ping.view")
        #expect(client.route.isAtHome)
    }

    @Test("A cover written down at one address is fetched from the other, by the server that owns both")
    func signingFollowsTheRoute() async throws {
        let server = TwoDoorServer(descriptor: descriptor())
        let other = TwoDoorServer(descriptor: ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "j"
        ))
        let signers = SigningServers()
        signers.update([server, other])

        let writtenAtHome = URL(string: "http://192.168.1.10:4533/rest/getCoverArt.view?id=al-1")!
        #expect(signers.owner(of: writtenAtHome) === server, "a server owns what is under either of its addresses")
        // Away: the request goes to the main address.
        #expect(await signers.request(for: writtenAtHome).url?.host() == "music.example.test")
        #expect(signers.current(writtenAtHome).host() == "music.example.test")

        // Home again: one written while away goes to the home address.
        server.follow(ServerRoute(descriptor(), active: home))
        let writtenAway = URL(string: "https://music.example.test/rest/getCoverArt.view?id=al-1")!
        #expect(await signers.request(for: writtenAway).url?.absoluteString
            == "http://192.168.1.10:4533/rest/getCoverArt.view?id=al-1")
        #expect(await signers.request(for: URL(string: "https://nobody.example.test/x.jpg")!).url?.host() == "nobody.example.test")
    }

    // MARK: - Asking the home address

    @Test("What is asked of a home address carries no sign-in, and only that kind of server counts as an answer")
    func probe() throws {
        let navidrome = try #require(AddressProbe.request(to: home, as: .navidrome))
        #expect(navidrome.url?.path() == "/rest/ping.view")
        let names = Set(URLComponents(url: try #require(navidrome.url), resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? [])
        #expect(names == ["f", "v", "c"], "no user, token, salt, password or key")
        #expect(navidrome.allHTTPHeaderFields?["Authorization"] == nil)
        let books = try #require(AddressProbe.request(to: URL(string: "http://10.0.0.5:13378/abs")!, as: .audiobookshelf))
        #expect(books.url?.absoluteString == "http://10.0.0.5:13378/abs/status")
        #expect(books.allHTTPHeaderFields?["Authorization"] == nil)

        // What the two public demo servers answered, 2026-12-26.
        let subsonic = Data(#"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome","serverVersion":"0.66.0","openSubsonic":true,"error":{"code":10,"message":"missing parameter: 'u'"}}}"#.utf8)
        let shelf = Data(#"{"app":"audiobookshelf","serverVersion":"3.0.1","isInit":true,"language":"en-us","authMethods":["local"]}"#.utf8)
        #expect(AddressProbe.isAnswer(subsonic, status: 200, from: .navidrome))
        #expect(AddressProbe.isAnswer(shelf, status: 200, from: .audiobookshelf))
        #expect(AddressProbe.isAnswer(Data(#"{"isInit":true,"language":"en-us"}"#.utf8), status: 200, from: .audiobookshelf),
                "an older Audiobookshelf, which does not name itself")

        // Somebody else's machine at the same private address.
        #expect(!AddressProbe.isAnswer(Data("<html><title>Router</title></html>".utf8), status: 200, from: .navidrome))
        #expect(!AddressProbe.isAnswer(shelf, status: 200, from: .navidrome), "the other kind of server is not this one")
        #expect(!AddressProbe.isAnswer(subsonic, status: 200, from: .audiobookshelf))
        #expect(!AddressProbe.isAnswer(subsonic, status: 401, from: .navidrome), "a gateway's refusal is not the server")
        #expect(!AddressProbe.isAnswer(Data("[]".utf8), status: 200, from: .audiobookshelf))
    }

    // MARK: - Which address a server is on

    @Test("At launch a server is signed in to by its home address when it answers there")
    func connectsAtHome() async throws {
        let (first, _) = try await saved(descriptor())
        let door = Door()
        door.set(.server, at: home)
        let fixture = makeStore(defaults: first.defaults, credentials: first.credentials, door: door)

        await fixture.store.connectAll()

        let id = try #require(fixture.store.connections.first?.id)
        let live = try #require(fixture.store.server(id: id) as? TwoDoorServer)
        #expect(await live.authenticatedAt == [home], "the sign-in went to the address that answers, not the other first")
        #expect(fixture.store.routes[id]?.isAtHome == true)
        #expect(fixture.store.activeAddress(of: id) == home)
        #expect(fixture.store.connections.first?.status.isConnected == true)
    }

    @Test("Away from home the main address is used, and the home one is asked once")
    func connectsAway() async throws {
        let (first, _) = try await saved(descriptor())
        let fixture = makeStore(defaults: first.defaults, credentials: first.credentials)

        await fixture.store.connectAll()

        let id = try #require(fixture.store.connections.first?.id)
        let live = try #require(fixture.store.server(id: id) as? TwoDoorServer)
        #expect(await live.authenticatedAt == [main])
        #expect(fixture.store.routes[id]?.isAtHome == false)
        #expect(fixture.door.asked == [home])
    }

    @Test("Connecting does not wait for a home address that is slow to answer; it is asked again and the server moves")
    func connectingDoesNotWaitForASlowHome() async throws {
        let (first, _) = try await saved(descriptor())
        let fixture = makeStore(defaults: first.defaults, credentials: first.credentials)
        // The house answers, but not for a second and a half: longer than
        // connecting will wait, shorter than the probe's own patience.
        fixture.store.askHome = { url, _, _ in
            guard url == home else { return .nothing }
            try? await Task.sleep(for: .milliseconds(1500))
            return .server
        }
        var moves: [URL] = []
        fixture.store.onServerMoved = { _, _, new, _ in moves.append(new.active) }

        let start = ContinuousClock.now
        await fixture.store.connectAll()
        let waited = ContinuousClock.now - start

        let id = try #require(fixture.store.connections.first?.id)
        let live = try #require(fixture.store.server(id: id) as? TwoDoorServer)
        #expect(waited < .milliseconds(1300), "connecting waited \(waited) for the house: a car's Play is waiting on it")
        #expect(await live.authenticatedAt == [main], "it went by the main address meanwhile")
        #expect(fixture.store.connections.first?.status.isConnected == true)

        // Asked again, unhurried: the same object moves home.
        for _ in 0..<60 where moves.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(moves == [home])
        #expect(fixture.store.server(id: id) === live)
        #expect(fixture.store.routes[id]?.isAtHome == true)
    }

    @Test("On mobile data alone an address on the listener's own network is not asked at all")
    func mobileDataDoesNotWaitForHome() async throws {
        let (first, _) = try await saved(descriptor())
        let door = Door()
        door.set(.server, at: home)
        let fixture = makeStore(defaults: first.defaults, credentials: first.credentials, door: door)
        fixture.store.localNetworkInReach = false

        await fixture.store.connectAll()

        #expect(door.asked.isEmpty, "a car that says play on the road must not wait two seconds for the house")
        let id = try #require(fixture.store.connections.first?.id)
        #expect(fixture.store.activeAddress(of: id) == main)

        // A home address that is not a local one (a VPN's name) is still asked.
        let vpn = URL(string: "https://nas.tailnet-name.ts.net")!
        let (second, _) = try await saved(descriptor(home: vpn))
        let other = Door()
        let again = makeStore(defaults: second.defaults, credentials: second.credentials, door: other)
        again.store.localNetworkInReach = false
        await again.store.connectAll()
        #expect(other.asked == [vpn])
    }

    @Test("A server with one address is never asked anything")
    func oneAddress() async throws {
        let (first, _) = try await saved(descriptor(home: nil))
        let fixture = makeStore(defaults: first.defaults, credentials: first.credentials)
        await fixture.store.connectAll()
        await fixture.store.settleRoutes()
        #expect(fixture.door.asked.isEmpty)
        let id = try #require(fixture.store.connections.first?.id)
        #expect(fixture.store.routes[id] == nil)
        #expect(fixture.store.activeAddress(of: id) == main)
    }

    @Test("When the network changes the live server moves, once, and is the same object afterwards")
    func movesWithTheNetwork() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(), door: door)
        let id = server.descriptor.id
        var moves: [(from: URL, to: URL)] = []
        var oldAnswered: [Bool] = []
        fixture.store.onServerMoved = { _, old, new, oldStillAnswers in
            moves.append((old.active, new.active))
            oldAnswered.append(oldStillAnswers)
        }

        // Home: the server answers on the local address.
        door.set(.server, at: home)
        await fixture.store.settleRoutes()
        #expect(server.route.active == home)
        #expect(moves.map(\.to) == [home])
        #expect(oldAnswered == [false], "the address for outside does not answer from inside this house")
        #expect(fixture.store.server(id: id) === server, "one live object for each saved server (§3.105)")

        // Nothing changed: nothing is announced a second time.
        await fixture.store.settleRoutes()
        #expect(moves.count == 1)

        // Out of the door.
        door.set(.nothing, at: home)
        await fixture.store.settleRoutes()
        #expect(server.route.active == main)
        #expect(moves.map(\.to) == [home, main])
        #expect(moves.last?.from == home)
        #expect(fixture.store.server(id: id) === server)
        #expect(fixture.store.routes[id]?.isAtHome == false)
    }

    @Test("Coming home, the store says whether the address for outside still answers; going out it does not ask")
    func comingHomeAsksAfterTheOldAddress() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(), door: door)
        var oldAnswered: [Bool] = []
        fixture.store.onServerMoved = { _, _, _, oldStillAnswers in oldAnswered.append(oldStillAnswers) }

        door.set(.server, at: home)
        door.set(.server, at: main)
        await fixture.store.settleRoutes()
        #expect(server.route.active == home)
        #expect(oldAnswered == [true])
        #expect(door.asked == [home, main], "home first; the old address once, and only because it moved")

        door.set(.nothing, at: home)
        await fixture.store.settleRoutes()
        #expect(server.route.active == main)
        #expect(oldAnswered == [true, false], "the address it left did not answer: that is why it left")
        #expect(door.asked == [home, main, home])
    }

    @Test("Somebody else's machine at the home address is not the server")
    func strangerAtHomeAddress() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(), door: door)
        for answer in [AddressProbe.Answer.somethingElse, .untrustedCertificate, .nothing] {
            door.set(answer, at: home)
            await fixture.store.settleRoutes()
            #expect(server.route.active == main, "\(answer)")
        }
    }

    // MARK: - Adding and removing the address

    @Test("A home address is added with no sign-in, the id does not move, and it is used at once if it answers")
    func addingAHomeAddress() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        let id = server.descriptor.id
        let signIns = await server.authenticatedAt.count
        door.set(.server, at: home)

        let inUse = try await fixture.store.setHomeAddress(home, for: id)

        #expect(inUse)
        #expect(server.route.active == home)
        #expect(fixture.store.connections.first?.id == id, "the id is what every download is filed under (§3.53)")
        #expect(fixture.store.connections.first?.descriptor.homeURL == home)
        #expect(ServerStore.savedDescriptors(in: fixture.defaults).first?.homeURL == home, "and it is saved")
        #expect(await server.authenticatedAt.count == signIns, "no password is asked for, so nothing signs in again")
        #expect(fixture.store.server(id: id) === server)

        // Taken away again: back to the main address, and nothing left saved.
        let stillInUse = try await fixture.store.setHomeAddress(nil, for: id)
        #expect(!stillInUse)
        #expect(server.route.active == main)
        #expect(server.route.addresses == [main])
        #expect(ServerStore.savedDescriptors(in: fixture.defaults).first?.homeURL == nil)
        #expect(fixture.store.routes[id] == nil)
    }

    @Test("An address that does not answer is kept; one where something else answers is refused")
    func whatIsKept() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        let id = server.descriptor.id

        // Added from somewhere else: kept for when the listener is home.
        #expect(try await fixture.store.setHomeAddress(home, for: id) == false)
        #expect(fixture.store.connections.first?.descriptor.homeURL == home)
        #expect(server.route.active == main)

        let router = URL(string: "http://192.168.1.1")!
        door.set(.somethingElse, at: router)
        await #expect(throws: ServerStore.HomeAddressProblem.notThisServer) {
            try await fixture.store.setHomeAddress(router, for: id)
        }
        for same in ["https://music.example.test/", "https://music.example.test:443", "https://MUSIC.example.test"] {
            await #expect(throws: ServerStore.HomeAddressProblem.sameAsMain, "\(same)") {
                try await fixture.store.setHomeAddress(URL(string: same)!, for: id)
            }
        }
        #expect(fixture.store.connections.first?.descriptor.homeURL == home, "a refusal changes nothing")
    }

    @Test("Signing in again by the home address is the same library: same id, both addresses kept")
    func signingInAgainByEitherAddress() async throws {
        let door = Door()
        door.set(.server, at: home)
        let (fixture, server) = try await saved(descriptor(), door: door)
        let id = server.descriptor.id

        // The main address typed again, as a listener fixing a password does.
        let again = try await fixture.store.test(kind: .navidrome, baseURL: main, username: "jacob", password: "new")
        #expect(again.descriptor.id == id)
        #expect(again.descriptor.homeURL == home, "the home address is not lost to a new password")
        #expect(again.server.route.active == home, "and the sign-in goes by whichever answers from here")

        // The home address typed as the main one: still the same library, and
        // a server has each address once.
        let byHome = try await fixture.store.test(kind: .navidrome, baseURL: home, username: "jacob", password: "new")
        #expect(byHome.descriptor.id == id)
        #expect(byHome.descriptor.baseURL == home)
        #expect(byHome.descriptor.homeURL == nil)

        // Another account is another library, as it always was.
        let other = try await fixture.store.test(kind: .navidrome, baseURL: main, username: "someone", password: "x")
        #expect(other.descriptor.id != id)
    }

    // MARK: - An edit from the server's own page (1.4)

    private let moved = URL(string: "https://music.moved.example.test")!

    private final class Edits: @unchecked Sendable {
        var ids: [UUID] = []
    }

    /// Editing a saved server's address minted a new library id: its home
    /// address and pin were dropped at once, and its downloads, places and
    /// queues were detached until the next launch re-filed them under the
    /// kind's only server anyway (§3.53).
    @Test("A saved server edited from its own page keeps its id and its address at home, whatever was changed")
    func anEditKeepsTheIdentity() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(), door: door)
        let id = server.descriptor.id

        // The rule this is the exception to: from nothing, another address
        // or another account is another library.
        let fresh = try await fixture.store.test(kind: .navidrome, baseURL: moved, username: "jacob", password: "secret")
        #expect(fresh.descriptor.id != id)

        let edited = try await fixture.store.test(
            kind: .navidrome, baseURL: moved, username: "jacob", credential: .password("secret"), replacing: id
        )
        #expect(edited.descriptor.id == id, "the id is what every download, place and queue is filed under")
        #expect(edited.descriptor.baseURL == moved)
        #expect(edited.descriptor.homeURL == home, "the address at home stays with the library")

        let renamed = try await fixture.store.test(
            kind: .navidrome, baseURL: main, username: "jake", credential: .password("secret"), replacing: id
        )
        #expect(renamed.descriptor.id == id)
        #expect(renamed.descriptor.username == "jake")

        // The saved home address typed as the main one: each address once.
        let byHome = try await fixture.store.test(
            kind: .navidrome, baseURL: home, username: "jacob", credential: .password("secret"), replacing: id
        )
        #expect(byHome.descriptor.id == id)
        #expect(byHome.descriptor.homeURL == nil)

        // An id that is not a saved server of this kind is a sign-in like
        // any other: nothing is handed an identity by being told one.
        let stranger = try await fixture.store.test(
            kind: .navidrome, baseURL: moved, username: "jacob", credential: .password("secret"), replacing: UUID()
        )
        #expect(stranger.descriptor.id != id)
        let otherKind = try await fixture.store.test(
            kind: .audiobookshelf, baseURL: moved, username: "jacob", credential: .password("secret"), replacing: id
        )
        #expect(otherKind.descriptor.id != id)
    }

    @Test("An edit that moves the library says so, once; a new password alone says nothing")
    func anEditIsAnnounced() async throws {
        let (fixture, server) = try await saved(descriptor(home: nil))
        let id = server.descriptor.id
        let edits = Edits()
        fixture.store.onServerEdited = { edits.ids.append($0) }

        // Nothing signed for the old address is stale after a new password:
        // resume data and cached pages are left alone.
        _ = try await fixture.store.testAndCommit(
            kind: .navidrome, baseURL: main, username: "jacob", credential: .password("new"), replacing: id
        )
        #expect(edits.ids.isEmpty)

        _ = try await fixture.store.testAndCommit(
            kind: .navidrome, baseURL: moved, username: "jacob", credential: .password("new"), replacing: id
        )
        #expect(edits.ids == [id])
        #expect(fixture.store.connections.map(\.id) == [id], "one server, the same one")
        #expect(ServerStore.savedDescriptors(in: fixture.defaults).map(\.baseURL) == [moved])
        #expect(ServerStore.savedDescriptors(in: fixture.defaults).map(\.id) == [id])

        _ = try await fixture.store.testAndCommit(
            kind: .navidrome, baseURL: moved, username: "jake", credential: .password("new"), replacing: id
        )
        #expect(edits.ids == [id, id], "an account renamed is a move as well")
    }

    @Test("A saved server's form has changed only when its sign-in differs from what is saved")
    func theFormKnowsWhatChanged() {
        var form = ServerSetupForm(kind: .navidrome, existing: descriptor(home: nil))
        #expect(!form.hasChanged, "opened and left alone: there is nothing to save")
        #expect(!form.changesWhereItIs)

        form.secret = "new password"
        #expect(form.hasChanged)
        #expect(!form.changesWhereItIs, "a new password moves nothing")
        let quiet = form.savedFooter

        form.secret = ""
        form.address = "  " + main.absoluteString + " "
        #expect(!form.hasChanged, "a space round the address is not a change")
        form.address = moved.absoluteString
        #expect(form.hasChanged)
        #expect(form.changesWhereItIs)
        #expect(form.savedFooter != quiet, "what Save will mean is said before it is pressed")

        form.address = main.absoluteString
        form.username = "jake"
        #expect(form.changesWhereItIs)

        // Not yet saved: there is nothing for it to be unchanged from.
        #expect(ServerSetupForm(kind: .navidrome).hasChanged)
        #expect(!ServerSetupForm(kind: .navidrome).changesWhereItIs)
    }

    @Test("Save on a saved server's page, with the address corrected, is the same library afterwards")
    func saveFromThePageKeepsTheLibrary() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(), door: door)
        let id = server.descriptor.id

        var form = ServerSetupForm(kind: .navidrome, existing: server.descriptor)
        form.address = moved.absoluteString
        form.secret = "secret"
        let outcome = await form.connect(to: fixture.store)

        #expect(outcome == .connected(libraries: []))
        let after = try #require(fixture.store.connections.first)
        #expect(fixture.store.connections.count == 1)
        #expect(after.id == id, "a download filed under the server before Save is found under it after")
        #expect(after.descriptor.baseURL == moved)
        #expect(after.descriptor.homeURL == home)
    }

    // MARK: - What is said before an address is typed (1.4, FI2)

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func note(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    private func resolver(_ answer: [String]?, noting asked: Asked = Asked()) -> HostResolver {
        HostResolver { host in
            asked.note(host)
            return answer
        }
    }

    @Test("An address at home is not needed for a server already on the listener's own network")
    func reachedDirectlyByHowItIsWritten() async {
        let asked = Asked()
        let unused = resolver(["203.0.113.7"], noting: asked)
        for local in ["http://192.168.1.10:4533", "http://nas.local:4533", "http://nas:4533", "https://music.home.arpa", "http://[fd00::10]:4533"] {
            #expect(await HomeAddressAdvice.isReachedDirectly(URL(string: local)!, resolver: unused), "\(local)")
        }
        // A tailnet is not the listener's own network: that range is carrier
        // NAT as well, and a faster address at home is what the field is for.
        for tailnet in ["http://100.101.102.103:4533", "http://nas.example.ts.net:4533"] {
            #expect(await !HomeAddressAdvice.isReachedDirectly(URL(string: tailnet)!, resolver: resolver(["192.168.1.10"], noting: asked)), "\(tailnet)")
        }
        // An address written out is what it is.
        #expect(await !HomeAddressAdvice.isReachedDirectly(URL(string: "https://203.0.113.7")!, resolver: resolver(["192.168.1.10"], noting: asked)))
        #expect(asked.all.isEmpty, "none of these is a name to look up")
    }

    @Test("A name is looked up, and only one that resolves wholly to the listener's own network counts")
    func reachedDirectlyByWhatItResolvesTo() async {
        let asked = Asked()
        #expect(await HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(["192.168.1.10"], noting: asked)))
        #expect(asked.all == ["music.example.test"])
        #expect(await HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(["192.168.1.10", "fd00::10"])))

        #expect(await !HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(["203.0.113.7"])))
        #expect(await !HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(["192.168.1.10", "203.0.113.7"])), "one door at home and one outside")
        #expect(await !HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(["100.101.102.103"])), "a tailnet")
        // Unknown is never "directly": wrongly said, it hides the field.
        #expect(await !HomeAddressAdvice.isReachedDirectly(main, resolver: resolver(nil)))
        #expect(await !HomeAddressAdvice.isReachedDirectly(main, resolver: resolver([])))
    }

    /// The system's own lookup, which every test above stands in for. No
    /// network is asked: `localhost` is answered by the machine. Each answer
    /// is an address and nothing else, with no interface after a `%` and no
    /// trailing zero byte from the C buffer it was read out of.
    @Test("The phone's own resolver answers with addresses as plain text")
    func theSystemResolver() throws {
        let answers = try #require(PlatformHTTP.resolvedAddresses(of: "localhost"))
        #expect(!answers.isEmpty)
        #expect(answers.contains("127.0.0.1") || answers.contains("::1"), "\(answers)")
        for answer in answers {
            #expect(PlatformHTTP.addressBytes(answer) != nil, "\(answer) is not an address")
            #expect(!answer.contains("%") && !answer.unicodeScalars.contains { $0.value == 0 })
        }
    }

    @Test("The other server's address at home suggests this one's, on this server's usual port")
    func suggestion() {
        let music = descriptor(home: nil)
        func books(home: String?) -> ServerDescriptor {
            ServerDescriptor(
                kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!,
                username: "jacob", homeURL: home.flatMap(URL.init(string:))
            )
        }
        let direct = books(home: "http://192.168.1.10:13378")
        #expect(HomeAddressAdvice.suggestion(for: music, among: [music, direct]) == URL(string: "http://192.168.1.10:4533"))
        #expect(HomeAddressAdvice.suggestion(for: direct, among: [music, direct]) == nil, "it has one already")
        #expect(HomeAddressAdvice.suggestion(for: descriptor(), among: [descriptor(), direct]) == nil)
        #expect(HomeAddressAdvice.suggestion(for: music, among: [music]) == nil)
        #expect(HomeAddressAdvice.suggestion(for: music, among: [music, books(home: nil)]) == nil)
        // Behind a proxy, with a certificate, or on another port, this
        // server's address is not something to guess from that one's.
        for other in ["https://books.home.arpa", "http://192.168.1.10:8080", "http://books.home.arpa", "http://203.0.113.7:13378"] {
            #expect(HomeAddressAdvice.suggestion(for: music, among: [music, books(home: other)]) == nil, "\(other)")
        }
        #expect(ServerKind.navidrome.usualPort == 4533)
        #expect(ServerKind.audiobookshelf.usualPort == 13378)
    }

    @Test("The row on the server's page says what the address at home is set to")
    func summaryOfTheRow() {
        let set = HomeAddressAdvice.summary(saved: home, isReachedDirectly: false)
        let unset = HomeAddressAdvice.summary(saved: nil, isReachedDirectly: false)
        let unneeded = HomeAddressAdvice.summary(saved: nil, isReachedDirectly: true)
        #expect(Set([set, unset, unneeded]).count == 3)
        #expect(HomeAddressAdvice.summary(saved: home, isReachedDirectly: true) == set, "what is saved is what the row says")
    }

    @Test("A suggested address is saved only when the server answers there")
    func usingASuggestion() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        let id = server.descriptor.id

        // Not typed by the listener, so not kept on the chance: nothing
        // answered, nothing saved, and it says so.
        let silent = await HomeAddressForm.use(home, on: fixture.store, for: id, kind: .navidrome)
        #expect(silent == .failed(HomeAddressAdvice.nothingAnswered))
        #expect(fixture.store.connections.first?.descriptor.homeURL == nil)

        door.set(.somethingElse, at: home)
        #expect(await HomeAddressForm.use(home, on: fixture.store, for: id, kind: .navidrome) == .failed(HomeAddressAdvice.nothingAnswered))
        #expect(fixture.store.connections.first?.descriptor.homeURL == nil)

        door.set(.server, at: home)
        #expect(await HomeAddressForm.use(home, on: fixture.store, for: id, kind: .navidrome) == .inUse)
        #expect(fixture.store.connections.first?.descriptor.homeURL == home)
        #expect(fixture.store.connections.first?.id == id)
    }

    // MARK: - The field

    @Test("A bare local address is tried as HTTPS, then as plain HTTP, and saved as whichever the server answered")
    func formFallsBackToPlainHTTPAtHome() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        door.set(.server, at: home)                       // http://192.168.1.10:4533
        var form = HomeAddressForm(server: server.descriptor)
        #expect(!form.hasChanged)
        form.address = " 192.168.1.10:4533 "
        #expect(form.hasChanged)

        let outcome = await form.save(to: fixture.store, for: server.descriptor.id)

        #expect(outcome == .inUse)
        #expect(fixture.store.connections.first?.descriptor.homeURL == home)
        #expect(door.asked == [URL(string: "https://192.168.1.10:4533")!, home], "HTTPS first, and asked no more than that")
        #expect(HomeAddressForm.note(for: outcome) != nil)
    }

    @Test("A bare local address that nothing answers at is not kept on a guess; one that says its scheme is")
    func formDoesNotGuessAScheme() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        let id = server.descriptor.id
        var form = HomeAddressForm(server: server.descriptor)

        // Away from home, or the server is off: neither scheme answers.
        form.address = "192.168.1.10:4533"
        guard case let .failed(why) = await form.save(to: fixture.store, for: id) else {
            Issue.record("kept, as \(String(describing: fixture.store.connections.first?.descriptor.homeURL))")
            return
        }
        #expect(why.contains("http://"))
        #expect(fixture.store.connections.first?.descriptor.homeURL == nil)

        // Said outright, it is kept for when they are home.
        form.address = "http://192.168.1.10:4533"
        #expect(await form.save(to: fixture.store, for: id) == .kept)
        #expect(fixture.store.connections.first?.descriptor.homeURL == home)
    }

    @Test("A port is one a server can listen on, or none")
    func ports() {
        for good in ["https://a.example.test", "https://a.example.test:443", "http://192.168.1.10:4533",
                     "http://192.168.1.10:65535", "http://[fe80::1]:4533", "http://[fe80::1]", "a.example.test:8443/music"] {
            #expect(ServerStore.parseBaseURL(good) != nil, "\(good)")
        }
        for bad in ["http://192.168.1.10:4533443", "http://192.168.1.10:65536", "http://192.168.1.10:0",
                    "https://a.example.test:99999999999999999999", "http://[fe80::1]:70000", "a.example.test:123456/music"] {
            #expect(ServerStore.parseBaseURL(bad) == nil, "\(bad)")
        }
    }

    @Test("A bare name on the internet is never downgraded, and what is refused says why")
    func formRefusals() async throws {
        let door = Door()
        let (fixture, server) = try await saved(descriptor(home: nil), door: door)
        let id = server.descriptor.id
        var form = HomeAddressForm(server: server.descriptor)

        form.address = "remote.example.test"
        door.set(.server, at: URL(string: "http://remote.example.test")!)
        #expect(await form.save(to: fixture.store, for: id) == .kept)
        #expect(fixture.store.connections.first?.descriptor.homeURL == URL(string: "https://remote.example.test")!)
        #expect(door.asked == [URL(string: "https://remote.example.test")!])

        for bad in ["jacob:secret@192.168.1.10", "192.168 .1.10", "ftp://192.168.1.10", "music.example.test",
                    "192.168.1.10:4533443", "http://192.168.1.10:0", "http://192.168.1.10:65536"] {
            form.address = bad
            guard case .failed = await form.save(to: fixture.store, for: id) else {
                Issue.record("\(bad) was kept")
                continue
            }
        }
        #expect(fixture.store.connections.first?.descriptor.homeURL == URL(string: "https://remote.example.test")!)

        form.address = ""
        #expect(await form.save(to: fixture.store, for: id) == .removed)
        #expect(fixture.store.connections.first?.descriptor.homeURL == nil)
    }
}
