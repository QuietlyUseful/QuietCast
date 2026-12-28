import Foundation
import Observation

/// Owns the set of configured servers, their live connections and their
/// capabilities.
///
/// The first of the focused `@Observable` stores that replace `AppEnvironment`.
/// Descriptors persist as JSON in `UserDefaults` — there are at most a handful,
/// they are not secret, and putting them in SwiftData would tangle connection
/// setup with the media cache. Secrets go to the Keychain, keyed by server ID.
@Observable
@MainActor
public final class ServerStore {

    /// A configured server and what we currently know about it.
    public struct Connection: Identifiable {
        public let descriptor: ServerDescriptor
        public var status: Status
        public var capabilities: ServerCapabilities?
        public var libraries: [RemoteLibrary]

        public var id: UUID { descriptor.id }
    }

    public enum Status: Equatable {
        case idle
        case connecting
        case connected(at: Date)
        case failed(ServerError)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    public private(set) var connections: [Connection] = []

    /// Set only through `install` and `uninstall`, which move
    /// `serversRevision` with it.
    @ObservationIgnored private var servers: [UUID: any MediaServer] = [:]

    /// Moves whenever a live server **object** is put in place or taken away.
    ///
    /// `connectedKinds` says which kinds can be fetched, and stays the same
    /// when a server is signed in to again without having dropped out first:
    /// the kind was connected before and is connected after, and what changed
    /// is the object, which holds the sign-in. Everything that keeps a server
    /// keyed its re-attach on `connectedKinds` alone, so it kept the old one
    /// (audit of 1.3, F2).
    public private(set) var serversRevision = 0

    /// What to key a re-attach on: `.task(id: servers.attachment)`.
    public struct Attachment: Hashable, Sendable {
        public let kinds: Set<MediaKind>
        public let revision: Int
    }

    public var attachment: Attachment {
        Attachment(kinds: connectedKinds, revision: serversRevision)
    }

    private func install(_ server: any MediaServer, for id: UUID) {
        if let live = servers[id], ObjectIdentifier(live) == ObjectIdentifier(server) { return }
        servers[id] = server
        serversRevision += 1
    }

    private func uninstall(_ id: UUID) {
        guard servers.removeValue(forKey: id) != nil else { return }
        serversRevision += 1
    }

    /// Puts `gate` in charge of saving this server's renewals, and shuts the
    /// one it replaces: a server object that is no longer the one in use must
    /// not write its sign-in over the one that is.
    private func adopt(_ gate: CommitGate, for id: UUID) {
        if let old = renewalGates.updateValue(gate, forKey: id), old !== gate { old.close() }
    }

    // MARK: - A server with two addresses

    /// Which address each server with a home address is on. Observed: a
    /// server's page says which.
    public private(set) var routes: [UUID: ServerRoute] = [:]

    /// The address a saved server is being reached by. Read from what is
    /// observed, so a view that shows it follows a move.
    public func activeAddress(of id: UUID) -> URL? {
        routes[id]?.active ?? connections.first { $0.id == id }?.descriptor.baseURL
    }

    /// How a home address is asked whether the server is there. A property so
    /// a test can answer for the network, as with `serverFactory`.
    @ObservationIgnored
    var askHome: @Sendable (URL, ServerKind, String?) async -> AddressProbe.Answer = {
        await AddressProbe.ask($0, as: $1, pin: $2)
    }

    /// False while the phone has mobile data and nothing else: an address on
    /// the listener's own network cannot answer then, so it is not asked, and
    /// a car that says "play" on the road does not wait for it. Kept current
    /// by whatever watches the network (`NetworkWatch`).
    @ObservationIgnored public var localNetworkInReach = true

    /// Called when a live server has moved from one of its addresses to the
    /// other, with where it was, where it is, and whether the address it
    /// left still answers (it is asked only on the way home: the address for
    /// outside usually works from inside too, and then nothing that is
    /// playing needs disturbing). `AppServices` uses it to carry on what is
    /// playing from the new one.
    @ObservationIgnored public var onServerMoved: (@MainActor (ServerDescriptor, ServerRoute, ServerRoute, Bool) -> Void)?

    /// How long **connecting** waits for the home address before it goes by
    /// the main one.
    ///
    /// **Not the probe's own two seconds.** Connecting is what a car's Play
    /// waits on, and an app that is not playing five seconds after Play loses
    /// the car (§3.106). A server on the same network answers this question
    /// in tens of milliseconds; one that has not answered by now is asked
    /// again, unhurried, once the server is connected (`askAgainLater`), and
    /// coming home then disturbs nothing that is playing.
    static let connectPatience: Duration = .milliseconds(700)

    /// Where a server should be reached: by its home address if it answers
    /// there, and by its main one otherwise.
    ///
    /// - Parameter limit: how long to wait for the home address, when
    ///   something is waiting on the answer. `nil` waits the probe's own time.
    /// - Returns: `timedOut` when `limit` passed with no answer either way.
    private func chooseRoute(
        for descriptor: ServerDescriptor,
        within limit: Duration? = nil
    ) async -> (route: ServerRoute, timedOut: Bool) {
        guard let home = descriptor.homeURL else { return (ServerRoute(descriptor), false) }
        if !localNetworkInReach, home.host().map({ AddressScope(host: $0) == .local }) ?? false {
            return (ServerRoute(descriptor), false)
        }
        let ask = askHome
        let kind = descriptor.kind
        let pin = descriptor.homePinnedCertificateSHA256
        let answer: AddressProbe.Answer?
        if let limit {
            answer = await AppServices.answer(within: limit) { await ask(home, kind, pin) }
        } else {
            answer = await ask(home, kind, pin)
        }
        return (ServerRoute(descriptor, active: answer == .server ? home : descriptor.baseURL), answer == nil)
    }

    /// Puts `server` on the address that answers, and says whether it moved.
    ///
    /// - Parameter announce: whether the move is told to `onServerMoved`: for
    ///   a server in use, and not for one still being signed in to.
    @discardableResult
    private func settleRoute(of server: any MediaServer, id: UUID, announce: Bool) async -> Bool {
        guard let asked = connections.first(where: { $0.id == id })?.descriptor else { return false }
        let chosen = await chooseRoute(for: asked).route
        // On the way home, with someone to tell: does the address for
        // outside still answer from here?
        var oldStillAnswers = false
        if announce, onServerMoved != nil, chosen.isAtHome, server.route.active == asked.baseURL {
            oldStillAnswers = await askHome(asked.baseURL, asked.kind, asked.pinnedCertificateSHA256) == .server
        }
        // The listener may have changed or removed the address meanwhile.
        guard connections.first(where: { $0.id == id })?.descriptor == asked else { return false }
        return adopt(chosen, by: server, as: asked, announce: announce, oldStillAnswers: oldStillAnswers)
    }

    private func adopt(
        _ chosen: ServerRoute,
        by server: any MediaServer,
        as descriptor: ServerDescriptor,
        announce: Bool,
        oldStillAnswers: Bool = false
    ) -> Bool {
        let old = server.route
        routes[descriptor.id] = descriptor.homeURL == nil ? nil : chosen
        guard chosen != old else { return false }
        server.follow(chosen)
        guard chosen.active != old.active else { return false }
        ServerLog.connection.info(
            "\(descriptor.kind.rawValue, privacy: .public) is now reached by its \(chosen.isAtHome ? "home" : "main", privacy: .public) address"
        )
        if announce { onServerMoved?(descriptor, old, chosen, oldStillAnswers) }
        return true
    }

    @ObservationIgnored private var routeCheck: Task<Void, Never>?

    /// The network changed: a moment later, each server with a home address
    /// is asked again which one answers. A moment later because a change
    /// arrives as a flurry, and an interface that has only just come up
    /// refuses its first request.
    public func networkChanged() {
        guard connections.contains(where: { $0.descriptor.homeURL != nil }) else { return }
        routeCheck?.cancel()
        routeCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await self?.settleRoutes()
        }
    }

    /// Connecting did not wait for a home address that was slow to answer
    /// (`connectPatience`): it is asked again, with all the time it needs.
    ///
    /// **A server that cannot be reached is tried again only if this moved
    /// it.** Trying again is connecting, which would come back here, and a
    /// phone on a network where neither address answers would go round for
    /// as long as it stayed there.
    private func askAgainLater() {
        guard askingAgain == nil else { return }
        askingAgain = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            await self?.settleRoutes(retryingOnlyIfMoved: true)
            self?.askingAgain = nil
        }
    }

    @ObservationIgnored private var askingAgain: Task<Void, Never>?

    /// Asks every server with a home address which of its addresses answers,
    /// now, and moves the ones that have changed. One that could not be
    /// reached at all is tried again afterwards, by its new address.
    public func settleRoutes() async {
        await settleRoutes(retryingOnlyIfMoved: false)
    }

    private func settleRoutes(retryingOnlyIfMoved: Bool) async {
        var moved = false
        for connection in connections where connection.descriptor.homeURL != nil {
            guard let server = servers[connection.id] else { continue }
            if await settleRoute(of: server, id: connection.id, announce: true) { moved = true }
        }
        guard !unreachableServerIDs.isEmpty, moved || !retryingOnlyIfMoved else { return }
        await retryUnreachableServersNow()
    }

    /// Why a home address was not kept.
    public enum HomeAddressProblem: Error, Equatable, Sendable {
        /// It is the server's main address.
        case sameAsMain
        /// Something answered there, and it is not this kind of server.
        case notThisServer
        /// It presents a certificate that is not trusted: the listener is
        /// shown it and may pin it.
        case untrusted(UntrustedCertificateInfo?)
        case noSuchServer
    }

    /// Records, changes or removes (`nil`) a saved server's home address.
    ///
    /// **No sign-in, and the server's id does not move**: it is the same
    /// library and the same account by another door, and the id is what every
    /// download, position and saved queue is filed under (§3.53).
    ///
    /// An address that does not answer is kept all the same, since the
    /// listener may be adding it from somewhere else; one where something
    /// else answers is not.
    ///
    /// - Returns: whether the server is being reached by it now.
    @discardableResult
    public func setHomeAddress(
        _ address: URL?,
        pinnedCertificateSHA256 pin: String? = nil,
        for id: UUID,
        answered: AddressProbe.Answer? = nil
    ) async throws -> Bool {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { throw HomeAddressProblem.noSuchServer }
        var descriptor = connections[index].descriptor
        let home = address.map(Self.normalise)
        var answer = AddressProbe.Answer.nothing
        if let home {
            // The same place however it is spelt: `https://x:443` is `https://x`.
            guard ServerOrigin.origin(of: home) != ServerOrigin.origin(of: descriptor.baseURL)
                || home.path() != descriptor.baseURL.path()
            else { throw HomeAddressProblem.sameAsMain }
            // `answered`: what the address said when the caller asked it a
            // moment ago, so it is not asked twice.
            if let answered { answer = answered } else { answer = await askHome(home, descriptor.kind, pin) }
            switch answer {
            case .somethingElse: throw HomeAddressProblem.notThisServer
            case .untrustedCertificate: throw HomeAddressProblem.untrusted(await inspectCertificate(at: home))
            case .server, .nothing: break
            }
        }
        guard let current = connections.firstIndex(where: { $0.id == id }) else { throw HomeAddressProblem.noSuchServer }
        descriptor = connections[current].descriptor
        descriptor.homeURL = home
        descriptor.homePinnedCertificateSHA256 = home == nil ? nil : pin
        let was = connections[current]
        connections[current] = Connection(
            descriptor: descriptor, status: was.status, capabilities: was.capabilities, libraries: was.libraries
        )
        saveDescriptors(connections.map(\.descriptor))
        guard let server = servers[id] else {
            routes[id] = nil
            return false
        }
        // It has just been asked, so it is not asked again: on it if the
        // server answered there, on the main address if not or if it has gone.
        let active = home.flatMap { answer == .server ? $0 : nil } ?? descriptor.baseURL
        _ = adopt(ServerRoute(descriptor, active: active), by: server, as: descriptor, announce: true)
        return server.route.isAtHome
    }

    /// One connection attempt at a time for each server: see `connect(at:)`.
    @ObservationIgnored private var connecting: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let credentials: CredentialStoring

    /// How a live server instance is built.
    ///
    /// Deliberately **internal**, not public — it exists so `@testable` code can
    /// substitute a stub, and it must not become part of the app's API. Without
    /// it `connectAll()` reaches straight for `NavidromeServer` and
    /// `AudiobookshelfServer`, which means the one path every single launch goes
    /// through — and the one that gates the car's first screen — cannot be
    /// exercised without a network.
    @ObservationIgnored
    var serverFactory: @MainActor (ServerDescriptor, ServerCredential, @escaping @Sendable (ServerCredential) -> Void) -> any MediaServer = {
        ServerStore.makeServer(descriptor: $0, credential: $1, credentialUpdated: $2)
    }
    @ObservationIgnored private let defaults: any KeyValueStore
    /// Internal rather than private for one reader: `Showcase`, which seeds a
    /// preferences suite of its own with two made-up servers in exactly the
    /// shape this store reads.
    @ObservationIgnored nonisolated static let descriptorsKey = "quietcast.servers.descriptors"

    public init(credentials: CredentialStoring = PlatformCredentials.store(), defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.credentials = credentials
        self.defaults = defaults
        connections = loadDescriptors().map {
            Connection(descriptor: $0, status: .idle, capabilities: nil, libraries: [])
        }
        discardOrphanedCredentials()
        publishCertificatePins()
        publishRequestHeaders()
    }

    /// Called with a server's id when the listener removes it.
    ///
    /// `AppServices` uses it to delete the server's download resume data,
    /// which is a signed request (`DownloadStore.discardResumeData`). A
    /// closure stored on this store that captures the download manager, a
    /// different object: no cycle.
    @ObservationIgnored public var onServerRemoved: (@MainActor (UUID) -> Void)?

    /// Called with a server's id when its address or its account was changed
    /// on its own page, and it kept its identity (`test(…replacing:)`, 1.4).
    ///
    /// The downloads, places and queues filed under the id stay where they
    /// are, which is the point. Two things do not survive the move:
    /// a part-fetched download's resume record, which is a request signed
    /// for the address it has left, and the library pages cached from it.
    /// `AppServices` drops both. Stored on this store and capturing other
    /// objects, as `onServerRemoved` is: no cycle.
    @ObservationIgnored public var onServerEdited: (@MainActor (UUID) -> Void)?

    /// Hands the live servers to `SigningServers`, so a cover URL is signed by
    /// the server it is on at the moment it is fetched, and by no other.
    ///
    /// Called wherever `servers` changes. A removed server must stop signing
    /// at once: its credential has just been deleted from the Keychain, and
    /// the instance holding it in memory is the last copy.
    private func publishSigners() {
        SigningServers.shared.update(Array(servers.values))
    }

    /// Hands the recorded pins to `PinnedHosts`, so cover-art fetches outside
    /// `ServerHTTPClient` trust the same certificates the connections do.
    ///
    /// Called from `init` and from every path that changes the descriptor list,
    /// rather than read on demand: the three artwork callers are in Core, on
    /// other actors, and none of them should have to know this type exists.
    private func publishCertificatePins() {
        PinnedHosts.shared.update(PinnedHosts.pins(for: connections.map(\.descriptor)))
    }

    // MARK: - Request headers (1.4, F12)

    @ObservationIgnored private var hasPublishedHeaders = false

    /// The headers every saved server was given, by its main address, for
    /// `RequestHeaders`. **A store that has none and never had says
    /// nothing**: the registry is the process's, and a second store (there
    /// is one in the app; a test makes hundreds) would empty it.
    private func publishRequestHeaders(_ descriptors: [ServerDescriptor]? = nil) {
        let all = (descriptors ?? connections.map(\.descriptor)).map { descriptor in
            (base: descriptor.baseURL, headers: (try? credentials.requestHeaders(for: descriptor.id)) ?? [])
        }
        guard hasPublishedHeaders || all.contains(where: { !$0.headers.isEmpty }) else { return }
        hasPublishedHeaders = true
        RequestHeaders.shared.replaceAll(all)
    }

    /// Whether a saved server is signed in to with an API key: its page
    /// opens on the key, and a refusal speaks of a key (`ServerCredential.isAPIKey`).
    public func signsInByAPIKey(_ id: UUID) -> Bool {
        ((try? credentials.credential(for: id)) ?? nil)?.isAPIKey ?? false
    }

    /// What a server's row says, on iPhone and on Android: Core's sentence,
    /// with what the store knows about how the listener signed in.
    public func summary(of connection: Connection?) -> String {
        ServerConnectionSummary.text(
            for: connection, signedInByKey: connection.map { signsInByAPIKey($0.id) } ?? false
        )
    }

    /// What a saved server is sent, for its page. The values are secrets:
    /// for a field that hides them, never for a log.
    public func requestHeaders(for id: UUID) -> [RequestHeader] {
        (try? credentials.requestHeaders(for: id)) ?? []
    }

    public enum RequestHeadersOutcome: Equatable, Sendable {
        /// Kept, and the server answered at its main address with them.
        case answered
        /// Kept, and something that is not the server answered: a gateway's
        /// page, most likely, so a name or a value is wrong.
        case notTheServer
        /// Kept, and the main address did not answer from this network: at
        /// home behind an address that only works outside, or offline.
        case notTried
        case removed
        case failed
    }

    /// Changes a saved server's headers with no sign-in asked again.
    ///
    /// **Kept whatever the address says**, and what it said is reported: the
    /// main address often cannot be reached from the listener's own network
    /// (which is what the address at home is for), and refusing to keep a
    /// token there would make this a setting that can only be changed in a
    /// car park.
    @discardableResult
    public func setRequestHeaders(_ headers: [RequestHeader], for id: UUID) async -> RequestHeadersOutcome {
        guard let connection = connections.first(where: { $0.id == id }) else { return .failed }
        let descriptor = connection.descriptor
        do {
            try credentials.saveRequestHeaders(headers, for: id)
        } catch {
            ServerLog.connection.error("Request headers were not kept: \(LogSafe.describe(error), privacy: .public)")
            return .failed
        }
        hasPublishedHeaders = true
        publishRequestHeaders()
        ServerLog.connection.info(
            "\(descriptor.kind.rawValue, privacy: .public) is sent \(headers.count, privacy: .public) request headers"
        )
        let answer = await askMain(descriptor.baseURL, descriptor.kind, descriptor.pinnedCertificateSHA256)
        // What was refused for want of them may answer now, and the reverse.
        await reconnect(id: id)
        if headers.isEmpty { return .removed }
        switch answer {
        case .server: return .answered
        case .somethingElse: return .notTheServer
        case .nothing, .untrustedCertificate: return .notTried
        }
    }

    /// How the main address is asked whether the server is there. A
    /// property so a test can answer for it.
    @ObservationIgnored
    var askMain: @Sendable (URL, ServerKind, String?) async -> AddressProbe.Answer = { address, kind, pin in
        await AddressProbe.ask(address, as: kind, pin: pin)
    }

    /// Deletes stored secrets for servers this store has no descriptor for.
    ///
    /// **Keychain items outlive the app.** Deleting QuietCast from a phone
    /// leaves them behind, so a reinstall starts with an empty server list and
    /// a keychain still holding every password the previous install ever saved
    /// — for servers the user may have removed deliberately. `remove(id:)`
    /// deletes the one it knows about, and cannot know about those.
    ///
    /// Run at construction, which is the one moment the descriptor list is
    /// authoritative and complete. Deliberately quiet about failure: a keychain
    /// that will not answer is not a reason to fail a launch, and the next
    /// launch tries again.
    private func discardOrphanedCredentials() {
        guard let stored = try? credentials.storedServerIDs() else { return }
        let known = Set(connections.map(\.descriptor.id))
        let orphans = stored.subtracting(known)
        guard !orphans.isEmpty else { return }

        for id in orphans {
            try? credentials.delete(for: id)
        }
        // Counted, never named: the id identifies a server the user configured.
        ServerLog.library.info(
            "Discarded \(orphans.count, privacy: .public) orphaned credential(s)"
        )
    }

    // MARK: - Querying

    public var hasAnyServer: Bool { !connections.isEmpty }

    public func connection(kind: ServerKind) -> Connection? {
        connections.first { $0.descriptor.kind == kind }
    }

    /// The connection that owns a media kind.
    ///
    /// Derived from `providedKinds` rather than written out as
    /// `kind == .music ? .navidrome : .audiobookshelf`, which is what three
    /// separate views were doing. That expression is a table of which server
    /// serves what, copied three times, in the files least likely to be updated
    /// when a third server appears — and it is the same "answer from the entry,
    /// not from the tab" mistake that already made the favourite star silently
    /// do nothing.
    public func connection(providing kind: MediaKind) -> Connection? {
        connections.first { $0.descriptor.kind.providedKinds.contains(kind) }
    }

    /// Whether the server behind a media kind stores favourites at all.
    ///
    /// `false` when nothing is connected or capabilities have not arrived: a
    /// star that cannot be honoured must not be drawn.
    public func supportsFavourites(for kind: MediaKind) -> Bool {
        connection(providing: kind)?.capabilities?.supportsFavourites ?? false
    }

    /// Whether the server behind a media kind can create playlists and add or
    /// remove tracks, with the change visible to every other client.
    public func supportsPlaylistEditing(for kind: MediaKind) -> Bool {
        connection(providing: kind)?.capabilities?.supportsPlaylistEditing ?? false
    }

    /// Whether the server behind a media kind answers `getSimilarSongs2`
    /// and `getRandomSongs`: Navidrome. Audiobookshelf has neither.
    public func supportsRadio(for kind: MediaKind) -> Bool {
        connection(providing: kind)?.descriptor.kind == .navidrome
    }

    /// Whether a Library list offers Shuffle all: Music's, on a server that
    /// picks songs at random.
    public func offersShuffleAll(on filter: LibraryFilter) -> Bool {
        filter.kind == .music && supportsRadio(for: .music)
    }

    public func server(id: UUID) -> (any MediaServer)? { servers[id] }

    /// Resolves any cover reference to a URL that can actually be fetched.
    ///
    /// Subsonic addresses cover art by its own opaque token, in a different
    /// identifier space from entity ids, and the URL has to carry auth in its
    /// query string — so a `.remote` reference cannot be turned into a URL by
    /// anything that has no server in hand. Three screens had their own copy of
    /// this switch and a fourth caller, the Now Playing presenter, had none at
    /// all and simply gave up on `.remote`, which is what left a downloaded
    /// track's lock screen blank.
    public func artworkURL(for artwork: ArtworkRef, size: Int = 600) async -> URL? {
        switch artwork {
        case let .url(url), let .local(url):
            return url
        case .none:
            return nil
        case let .remote(id):
            guard let server = server(id: id.serverID) else { return nil }
            return try? await server.artworkURL(for: id, size: size)
        }
    }

    /// The kinds that currently have a live server behind them.
    ///
    /// Views observe this rather than `connections.count`, which is set from
    /// saved descriptors at launch and never changes as servers come online or
    /// drop out — so keying on it meant a view attached once, before anything
    /// had connected, and never again.
    public var connectedKinds: Set<MediaKind> {
        var kinds: Set<MediaKind> = []
        for connection in connections where connection.status.isConnected {
            kinds.formUnion(connection.descriptor.kind.providedKinds)
        }
        return kinds
    }

    /// Every kind the listener has a server *saved* for, connected or not.
    ///
    /// Known synchronously — `init` loads the descriptors from `UserDefaults` —
    /// which is the point of it. `connectedKinds` cannot answer until the
    /// network has, so anything that shapes a screen from it has to wait; the
    /// car's tab bar in particular, which would otherwise appear empty, then
    /// change shape under a driver once the servers replied.
    ///
    /// Use this to decide **what to offer**, and `connectedKinds` to decide what
    /// can be fetched.
    public var configuredKinds: Set<MediaKind> {
        var kinds: Set<MediaKind> = []
        for connection in connections {
            kinds.formUnion(connection.descriptor.kind.providedKinds)
        }
        return kinds
    }

    /// Every descriptor id currently saved, connected or not.
    ///
    /// Read from `UserDefaults` in `init`, so it answers with no network — which
    /// is the point: `DownloadStore.adoptOrphanedServerIdentities` uses it to
    /// decide which manifests name a server that no longer exists, and that has
    /// to work in a tunnel like everything else about downloads.
    public var savedServerIDs: Set<UUID> {
        Set(connections.map(\.descriptor.id))
    }

    /// The one server for each kind, where the kind has exactly one.
    ///
    /// Deliberately silent where it is ambiguous. Its only caller re-files
    /// downloads onto the id it returns, and a guess there would attach a
    /// listener's audio to the wrong library.
    public var soleServerIDByKind: [MediaKind: UUID] {
        var byKind: [MediaKind: UUID] = [:]
        for kind in MediaKind.allCases {
            let owners = connections
                .map(\.descriptor)
                .filter { $0.kind.providedKinds.contains(kind) }
            if owners.count == 1 { byKind[kind] = owners[0].id }
        }
        return byKind
    }

    /// Live servers by the kind they serve, ready to hand to a store.
    public var serversByKind: [MediaKind: any MediaServer] {
        var byKind: [MediaKind: any MediaServer] = [:]
        for kind in MediaKind.allCases {
            byKind[kind] = server(providing: kind)
        }
        return byKind
    }

    /// The server that owns a given kind of media, if one is configured.
    public func server(providing kind: MediaKind) -> (any MediaServer)? {
        guard let descriptor = connections
            .map(\.descriptor)
            .first(where: { $0.kind.providedKinds.contains(kind) })
        else { return nil }
        return servers[descriptor.id]
    }

    /// The server for something about to play, connected first if it is not.
    ///
    /// `server(providing:)` is `nil` for a server that has not answered since
    /// launch, and `bootstrap()` tries only once: a car that asked for a book
    /// after a first attempt had failed in the garage was refused at once,
    /// with a good signal (§3.99). Throws why, so the player can say it, and
    /// does not ask again a server that has refused the sign-in.
    public func serverForPlayback(of kind: MediaKind, within limit: Duration? = nil) async throws -> any MediaServer {
        let limit = limit ?? playbackPatience
        guard let connection = connection(providing: kind) else { throw ServerError.notAuthenticated }
        let id = connection.id
        if case let .failed(error) = connection.status, error.needsServerPage { throw error }
        if let server = servers[id] { return server }
        if connection.status != .connecting {
            // Not awaited: it can wait two minutes for a network, and a
            // connection that arrives after the limit is still wanted.
            Task { await self.reconnect(id: id) }
        }
        let deadline = ContinuousClock.now + limit
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            if let server = servers[id] { return server }
            if case let .failed(error) = self.connections.first(where: { $0.id == id })?.status { throw error }
        } while ContinuousClock.now < deadline
        throw ServerError.network(detail: "timed out")
    }

    /// How long a play waits for its server. Replaced by tests, which cannot
    /// wait fifteen seconds.
    @ObservationIgnored var playbackPatience: Duration = .seconds(15)

    /// Called when a saved server that was not answering starts to.
    ///
    /// For a play that failed for want of it (`AppServices.wireServerReturn`).
    /// Not called for a sign-in made in the setup screen, which is the
    /// listener doing something else.
    @ObservationIgnored public var onServerConnected: (@MainActor (ServerKind) -> Void)?

    // MARK: - A sign-in that stops working

    /// Called when a server refuses the saved sign-in, at launch or later.
    @ObservationIgnored public var onSignInNeeded: (@MainActor (Connection) -> Void)?

    /// Listens for `server` saying its sign-in is refused.
    ///
    /// **Status was only ever set by connecting** (§3.99), so a sign-in that
    /// ran out while the app was open left every screen saying connected, and
    /// the "Sign in" strip, which is drawn from it, never appeared.
    private func watchSignIn(of server: any MediaServer) async {
        let id = server.descriptor.id
        let instance = ObjectIdentifier(server)
        await server.onSignInRefused { [weak self] error in
            Task { @MainActor in self?.signInRefused(error, id: id, instance: instance) }
        }
    }

    /// Only from the instance in use: one being replaced, or still connecting
    /// and about to report for itself, does not speak for the connection.
    private func signInRefused(_ error: ServerError, id: UUID, instance: ObjectIdentifier) {
        guard let live = servers[id], ObjectIdentifier(live) == instance,
              let index = connections.firstIndex(where: { $0.id == id }),
              connections[index].status.isConnected
        else { return }
        connections[index].status = .failed(error)
        ServerLog.connection.error(
            "\(self.connections[index].descriptor.kind.rawValue, privacy: .public) no longer accepts the saved sign-in"
        )
        onSignInNeeded?(connections[index])
    }

    // MARK: - Connecting

    /// Validates a server the user is adding, without saving anything.
    ///
    /// Returns the descriptor and the libraries found, so the setup UI can show
    /// what it is about to add before committing. Nothing is persisted until
    /// `commit` is called — a failed attempt leaves no trace.
    ///
    /// Carries the **authenticated server instance** forward rather than just the
    /// details used to build it. An earlier version rebuilt the server inside
    /// `commit` and never called `authenticate` on the replacement, so the
    /// instance the app went on to use held no session at all.
    public struct PendingConnection {
        public let descriptor: ServerDescriptor
        public let libraries: [RemoteLibrary]
        public let server: any MediaServer
        /// Opened by `commit`. Until then the server's renewed credentials go
        /// nowhere; after it, they go to the Keychain. See `test`.
        var committed = CommitGate()
        /// The headers the sign-in was made with, to be kept with it. `nil`
        /// leaves what is kept alone.
        var requestHeaders: [RequestHeader]? = nil
    }

    /// Whether a server built by `test` has been committed.
    ///
    /// `test` builds the server that `commit` keeps, and a server renews its
    /// own token (Audiobookshelf rotates the refresh token every time it
    /// does). It was handed `{ _ in }` for "credential updated", so a renewal
    /// after committing was never saved: the Keychain kept the refresh token
    /// the server had just retired, and the next launch could not sign in.
    /// But nothing may be saved for a server that is only being tried either,
    /// since a test that is never committed must leave no trace. So the
    /// closure saves only once this is open.
    final class CommitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        func openGate() { lock.withLock { open = true } }
        /// Shut again when the server is removed or replaced, so a renewal
        /// finishing afterwards cannot put its Keychain item back (CR6).
        func close() { lock.withLock { open = false } }
        var isOpen: Bool { lock.withLock { open } }
    }

    /// The gate each live server's renewals are saved through.
    @ObservationIgnored private var renewalGates: [UUID: CommitGate] = [:]

    /// Saves a renewed credential, saying so when the Keychain will not.
    ///
    /// It was `try?`. Audiobookshelf rotates the refresh token at every
    /// renewal, so a save that failed left the retired one stored, and the
    /// next launch asked for the password with nothing anywhere to say why
    /// (pre-submission hardening CR6).
    nonisolated static func saveRenewal(
        _ credential: ServerCredential,
        for id: UUID,
        kind: ServerKind,
        in credentials: CredentialStoring,
        through gate: CommitGate
    ) {
        guard gate.isOpen else { return }
        do {
            try credentials.save(credential, for: id)
        } catch {
            ServerLog.connection.error(
                "Could not save a renewed \(kind.rawValue, privacy: .public) sign-in: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// The id already saved for this exact server, when there is one.
    ///
    /// **A `ServerDescriptor.id` is not a connection's identity, it is the
    /// *library's*.** `MediaID` embeds it (`NavidromeServer.mediaID`,
    /// `AudiobookshelfServer`), so it is the first field of the key every
    /// download manifest, every locally-recorded position and every saved queue
    /// is stored under. Minting a fresh `UUID()` here — which is what happened
    /// on every sign-in, because `commit` replaces the descriptor of that kind
    /// wholesale — therefore renamed every track on the server. The manifests
    /// kept the old name, so the Downloads tab went on listing 4.6GB of audio
    /// that nothing in Library, Home, Search or CarPlay could match any more,
    /// and every downloaded album silently streamed. Nothing said so; the file
    /// was right there.
    ///
    /// Signing in again is not a rare event for a self-hosted app. A rotated
    /// password, an expired Audiobookshelf token, a keychain lost to a
    /// `CODE_SIGNING_ALLOWED=NO` install — all of them end at this screen, and
    /// all of them used to cost the listener every download on the device.
    ///
    /// Matched on what makes two connections the same library: the kind, the
    /// normalised base URL and the account. A different URL or a different user
    /// is a different library and takes a new id — see
    /// `DownloadStore.adoptOrphanedServerIdentities`, which is how a listener
    /// whose downloads were *already* orphaned gets them back.
    private func existingIdentity(kind: ServerKind, baseURL: URL, username: String) -> UUID? {
        existing(kind: kind, baseURL: baseURL, username: username)?.id
    }

    /// The saved server this sign-in is for, if it is one already here.
    ///
    /// **By either of its addresses** (1.4): signing in again from the sofa
    /// with the home address typed in is the same library as before, and a
    /// new id would detach every download on the phone from it (§3.53).
    private func existing(kind: ServerKind, baseURL: URL, username: String) -> ServerDescriptor? {
        connections
            .map(\.descriptor)
            .first { $0.kind == kind && $0.addresses.contains(baseURL) && $0.username == username }
    }

    /// Validates a server with a password. The ordinary case, and the only one
    /// Audiobookshelf has.
    public func test(
        kind: ServerKind,
        baseURL: URL,
        username: String,
        password: String,
        pinnedCertificateSHA256: String? = nil
    ) async throws -> PendingConnection {
        try await test(
            kind: kind,
            baseURL: baseURL,
            username: username,
            credential: .password(password),
            pinnedCertificateSHA256: pinnedCertificateSHA256
        )
    }

    /// Validates a server with whatever secret it was given.
    ///
    /// **The API-key path had every layer but this one.**
    /// `ServerCredential.apiKey`, `SubsonicAuth.Mode.apiKey` and
    /// `NavidromeServer.authMode` all handled it, and `fetchExtensions()`
    /// actively discovers whether the server advertises `apiKeyAuthentication`
    /// — but the only credential entry point in the app could produce nothing
    /// but `.password`, so every listener was on the salted-MD5 scheme that
    /// `SubsonicAuth`'s own doc comment calls "still a weak scheme, which is
    /// exactly why API-key auth is preferred whenever the server offers it".
    /// The preference was stated, implemented and unreachable.
    ///
    /// - Parameter username: required even for an API key, which does not use
    ///   it to authenticate. It is what `existingIdentity` matches on, and that
    ///   is what preserves the `ServerDescriptor.id` every download, position
    ///   and saved queue on the device is filed under — so dropping it for
    ///   key auth would mean switching a server from password to key silently
    ///   orphaning the lot. That is §3.53, committed on purpose.
    ///
    /// - Parameter replacing: the saved server this is an edit of, from its
    ///   own page (1.4). **An edit keeps the library's identity whatever was
    ///   changed.** Matching on address and account, as a sign-in from
    ///   nothing must, gave a server whose address was corrected a new id:
    ///   its home address and pin were dropped at once, and its downloads,
    ///   places and queues were detached until the next launch's re-filing
    ///   put them back under the kind's only server anyway (§3.53). The new
    ///   id bought one launch of two screens disagreeing, and nothing else.
    ///   `nil`, or an id that is not a saved server of this kind, is a
    ///   sign-in like any other.
    public func test(
        kind: ServerKind,
        baseURL: URL,
        username: String,
        credential: ServerCredential,
        pinnedCertificateSHA256: String? = nil,
        requestHeaders: [RequestHeader]? = nil,
        replacing: UUID? = nil
    ) async throws -> PendingConnection {
        let normalised = Self.normalise(baseURL)
        // **Sent from the first request** (1.4, F12): a server behind an
        // access gateway cannot be signed in to, or even asked whether it is
        // there, without them. `nil` keeps what the address already has.
        // Put back if the sign-in fails: nothing was saved, so nothing
        // should have changed.
        let headersBefore = RequestHeaders.shared.headers(givenFor: normalised)
        if let requestHeaders { RequestHeaders.shared.set(requestHeaders, for: normalised) }
        // Signing in again keeps the home address the server was given,
        // unless it is the one just typed as the main address: that is the
        // listener saying which is which, and a server has each address once.
        let edited = replacing.flatMap { id in
            connections.map(\.descriptor).first { $0.id == id && $0.kind == kind }
        }
        let before = edited ?? existing(kind: kind, baseURL: normalised, username: username)
        let keepsHome = before?.homeURL != nil && before?.homeURL != normalised
        let descriptor = ServerDescriptor(
            id: before?.id ?? UUID(),
            kind: kind,
            displayName: baseURL.host() ?? kind.displayName,
            baseURL: normalised,
            username: username,
            pinnedCertificateSHA256: pinnedCertificateSHA256,
            homeURL: keepsHome ? before?.homeURL : nil,
            homePinnedCertificateSHA256: keepsHome ? before?.homePinnedCertificateSHA256 : nil
        )

        ServerLog.connection.info(
            "Testing \(kind.rawValue, privacy: .public) at \(descriptor.baseURL.absoluteString, privacy: .private(mask: .hash))"
        )

        // Through `serverFactory`, like `connect` — that property exists so the
        // sign-in path can be exercised without a network, and this half of it
        // was reaching past it to the concrete adapters. Which mattered: the
        // identity this hands out is the key every download on the device is
        // filed under, and there was no way to write a test that said so.
        let gate = CommitGate()
        let server = serverFactory(descriptor, credential, { [credentials] updated in
            Self.saveRenewal(updated, for: descriptor.id, kind: kind, in: credentials, through: gate)
        })
        do {
            // By whichever of its addresses answers from here: the main one
            // may not be reachable from inside the house at all.
            server.follow(await chooseRoute(for: descriptor).route)
            try await server.authenticate()
            // **A key says whose it is.** An Audiobookshelf API key is typed
            // with no username, and the username is half of what the
            // library's identity is matched on above: a descriptor made with
            // the wrong one gets a new id, and every download, place and
            // saved queue is filed under the old one (§3.53). So the server
            // is asked, and the sign-in is made again under that name. Once:
            // the second time the names agree.
            if case .apiKey = credential,
               let named = await server.signedInUsername, !named.isEmpty, named != username {
                return try await test(
                    kind: kind,
                    baseURL: baseURL,
                    username: named,
                    credential: credential,
                    pinnedCertificateSHA256: pinnedCertificateSHA256,
                    requestHeaders: requestHeaders,
                    replacing: replacing
                )
            }
            let libraries = try await server.libraries()
            ServerLog.connection.info(
                "\(kind.rawValue, privacy: .public) authenticated, \(libraries.count) libraries"
            )
            return PendingConnection(
                descriptor: descriptor, libraries: libraries, server: server, committed: gate,
                requestHeaders: requestHeaders
            )
        } catch {
            if requestHeaders != nil { RequestHeaders.shared.set(headersBefore, for: normalised) }
            ServerLog.connection.error(
                "\(kind.rawValue, privacy: .public) test failed: \(LogSafe.describe(error), privacy: .public)"
            )
            throw error
        }
    }

    /// Tests a server and keeps it, **unless the sign-in was cancelled while
    /// it was being tested** (pre-submission hardening AR5).
    ///
    /// Cancel on the setup screen only closed the sheet. The test went on,
    /// and a slow server that answered afterwards was committed: added to the
    /// list, with its credential in the Keychain, after the listener had said
    /// not to. Cancellation is checked between the two, where nothing has
    /// been saved yet.
    public func testAndCommit(
        kind: ServerKind,
        baseURL: URL,
        username: String,
        credential: ServerCredential,
        pinnedCertificateSHA256: String? = nil,
        requestHeaders: [RequestHeader]? = nil,
        replacing: UUID? = nil
    ) async throws -> PendingConnection {
        let pending = try await test(
            kind: kind,
            baseURL: baseURL,
            username: username,
            credential: credential,
            pinnedCertificateSHA256: pinnedCertificateSHA256,
            requestHeaders: requestHeaders,
            replacing: replacing
        )
        guard !Task.isCancelled else {
            pending.committed.close()
            // Back to what is saved: `test` sent the headers it was given.
            if requestHeaders != nil {
                hasPublishedHeaders = true
                publishRequestHeaders()
            }
            throw ServerError.cancelled
        }
        try await commit(pending)
        return pending
    }

    /// Persists a connection that `test` already validated, and keeps its live,
    /// already-authenticated server instance.
    public func commit(_ pending: PendingConnection) async throws {
        let descriptor = pending.descriptor

        // Ask the adapter what to store rather than assuming the password.
        // Audiobookshelf hands back a bearer token here and the password is
        // dropped, which is what the setup screen tells the user happens.
        let credential = try await pending.server.persistableCredential
        await watchSignIn(of: pending.server)
        try credentials.save(credential, for: descriptor.id)
        if let headers = pending.requestHeaders {
            try credentials.saveRequestHeaders(headers, for: descriptor.id)
            // `test` put them in the registry itself; from here the registry
            // is what is saved, so taking them away is published too.
            hasPublishedHeaders = true
        }
        // From here a renewal is saved. After the save above, not before, so
        // the order on the Keychain is the order the credentials were issued.
        pending.committed.openGate()

        // The same server, as it was saved until now: for what an edit owes.
        let previous = connections.first { $0.id == descriptor.id }?.descriptor

        var descriptors = connections.map(\.descriptor)
        // Replace rather than duplicate when reconnecting the same kind.
        descriptors.removeAll { $0.kind == descriptor.kind }
        descriptors.append(descriptor)
        saveDescriptors(descriptors)

        // A server this replaces under a different identity (another address
        // or account) goes with its descriptor. The old instance stayed in
        // `servers`, holding its credential in memory and, now, able to sign;
        // and its Keychain item waited for the next launch's orphan sweep.
        let replaced = connections
            .filter { $0.descriptor.kind == descriptor.kind && $0.id != descriptor.id }
            .map(\.id)
        for id in replaced {
            uninstall(id)
            routes[id] = nil
            try? credentials.delete(for: id)
            renewalGates.removeValue(forKey: id)?.close()
            // Its transfers and resume data hold its sign-in too, and the
            // re-filing pass would otherwise move them under the new server
            // to be resumed against the old address (CR1).
            onServerRemoved?(id)
        }
        // The same server signed in to again is a new object under the same
        // id. The one it replaces is still alive wherever a request of its is
        // in flight, and its gate was left open: it could renew the old
        // session and save that over this sign-in (audit of 1.3, F3).
        install(pending.server, for: descriptor.id)
        adopt(pending.committed, for: descriptor.id)
        routes[descriptor.id] = descriptor.homeURL == nil ? nil : pending.server.route
        publishSigners()

        connections.removeAll { $0.descriptor.kind == descriptor.kind }
        connections.append(
            Connection(
                descriptor: descriptor,
                status: .connected(at: Date()),
                capabilities: await pending.server.capabilities,
                libraries: pending.libraries
            )
        )

        ServerLog.connection.info(
            "Saved \(descriptor.kind.rawValue, privacy: .public) as \(credential.redactedDescription, privacy: .public)"
        )

        // The same library at another address, or under another account:
        // what was signed for the old one, and what was cached from it, goes.
        // A new password alone changes neither.
        if let previous, previous.baseURL != descriptor.baseURL || previous.username != descriptor.username {
            ServerLog.connection.info("\(descriptor.kind.rawValue, privacy: .public) was edited and keeps its identity")
            onServerEdited?(descriptor.id)
        }
    }

    /// Brings every saved server online. Called at launch.
    ///
    /// Failures are recorded per connection rather than thrown: one unreachable
    /// server must not stop the other from working, and "Navidrome is offline"
    /// is a state the UI should show, not an error that blocks the app.
    /// Connects every saved server, **at the same time**.
    ///
    /// This was a `for` loop with an `await` in it, so two servers meant two
    /// round trips end to end — and a server that is switched off does not
    /// refuse, it times out, taking the *other* server's authentication down
    /// with it for however long that takes. Everything downstream waits on this:
    /// `bootstrap()` ends here, and on a CarPlay launch the car's first screen
    /// was behind it.
    ///
    /// Safe to run concurrently: every child is `@MainActor`, so the writes to
    /// `connections` are serialised and only the network waiting overlaps.
    /// The indices captured up front are only good until the first `await`:
    /// the listener can remove a server while it is connecting, which is why
    /// `connect(at:)` finds its connection again by id afterwards (CC1).
    public func connectAll() async {
        let indices = Array(connections.indices)
        guard indices.count > 1 else {
            for index in indices { await connect(at: index) }
            retryUnreachableServers()
            return
        }
        // Unstructured tasks rather than a task group: a group's child closure
        // capturing `self` here is a pattern the region-based isolation checker
        // rejects outright. `Task {}` inside a `@MainActor` method inherits that
        // isolation, which is exactly what makes the writes below safe — only
        // the waiting overlaps.
        let running = indices.map { index in
            Task { await self.connect(at: index) }
        }
        for task in running { await task.value }
        retryUnreachableServers()
    }

    // MARK: - Coming back by itself

    /// Whether a failed connection is the network's doing, and so worth
    /// trying again with nobody asking: no route, a timeout, a server or a
    /// proxy briefly unwell. A refused sign-in or a certificate that changed
    /// is the listener's to look at, and is never retried.
    public nonisolated static func isWorthRetrying(_ error: ServerError) -> Bool {
        switch error {
        case .network, .cancelled: true
        case let .httpStatus(code, _): code >= 500
        default: false
        }
    }

    /// The first wait before a server that could not be reached is tried
    /// again, doubling to `longestRetryDelay`.
    nonisolated static let firstRetryDelay: Duration = .seconds(10)
    nonisolated static let longestRetryDelay: Duration = .seconds(120)

    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// Replaced by tests, which cannot wait ten seconds.
    @ObservationIgnored var retryDelay: (first: Duration, longest: Duration) = (firstRetryDelay, longestRetryDelay)

    private var unreachableServerIDs: [UUID] {
        connections.compactMap { connection in
            if case let .failed(error) = connection.status, Self.isWorthRetrying(error) { return connection.id }
            return nil
        }
    }

    /// Keeps trying servers that could not be reached, until they answer
    /// (§3.91).
    ///
    /// **Nothing did.** `connectAll()` runs once per launch, so an app opened
    /// in a garage, a lift or a car park showed "connection error" for both
    /// servers until the listener tapped Retry or relaunched, however long
    /// they then spent on Wi-Fi; and until they did, positions listened to
    /// offline were not sent and downloads did not restart, since both wait
    /// on a connected server. Each attempt already waits for a network for
    /// up to two minutes (`waitsForConnectivity`), so in practice a server
    /// comes back within moments of the signal doing so. A connection
    /// changing is what every screen, the downloads and the progress sync
    /// already re-attach on.
    public func retryUnreachableServers() {
        guard retryTask == nil, !unreachableServerIDs.isEmpty else { return }
        let delays = retryDelay
        retryTask = Task { [weak self] in
            var delay = delays.first
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                let waiting = self.unreachableServerIDs
                guard !waiting.isEmpty else {
                    self.retryTask = nil
                    return
                }
                ServerLog.library.info(
                    "Trying \(waiting.count, privacy: .public) unreachable server(s) again"
                )
                for id in waiting {
                    guard let index = self.connections.firstIndex(where: { $0.id == id }) else { continue }
                    await self.connect(at: index)
                }
                delay = min(delay * 2, delays.longest)
            }
        }
    }

    /// Tries unreachable servers now, without waiting out the current delay:
    /// for the app coming back to the screen.
    public func retryUnreachableServersNow() async {
        retryTask?.cancel()
        retryTask = nil
        for id in unreachableServerIDs {
            guard let index = connections.firstIndex(where: { $0.id == id }) else { continue }
            await connect(at: index)
        }
        retryUnreachableServers()
    }

    /// Bumped each time the listener asks for everything to be fetched from
    /// their servers again. Home and Library reload when it moves.
    public private(set) var contentGeneration = 0

    /// Forgets every cached page and asks again.
    ///
    /// **A change made on the server never reached the app.** Pull-to-refresh
    /// reloaded only the one list on screen: every other list, and Home's
    /// shelves, went on answering from `LibraryCache` for up to an hour, so a
    /// book tidied up in Audiobookshelf stayed as it was on every screen the
    /// listener had not pulled on (reported 2026-09-26). This drops the whole
    /// cache, retries any server that is not connected, and bumps
    /// `contentGeneration` so what is on screen reloads too.
    ///
    /// Downloads are left alone: they are the listener's, not a cache.
    public func refreshContent(cache: LibraryCache = LibraryCache()) async {
        await cache.removeAll()
        let dropped = connections.filter { connection in
            switch connection.status {
            case .idle, .failed: true
            case .connecting, .connected: false
            }
        }
        for connection in dropped {
            await reconnect(id: connection.id)
        }
        contentGeneration += 1
    }

    public func reconnect(id: UUID) async {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        await connect(at: index)
        retryUnreachableServers()
    }

    /// Connects one saved server, or checks the one that is already here.
    ///
    /// **Never two at once for one server, and never a second object beside a
    /// live one** (audit of 1.3, F3). Every call used to build a server from
    /// the Keychain, including for a server that was connected: "Check now"
    /// on the status page, a retry button, a refresh. The two objects then
    /// held one Audiobookshelf refresh token between them. That token is
    /// replaced at every renewal and the old one is honoured for ten minutes,
    /// so whichever object renewed second, later than that, was refused, and
    /// if it was the one in use the listener was told to sign in again with
    /// nothing wrong on the server.
    private func connect(at index: Int) async {
        let id = connections[index].descriptor.id
        // Joined, not raced: the attempt in flight is asking the same server
        // with the same sign-in.
        if let running = connecting[id] {
            await running.value
            return
        }
        // A task of its own, so a caller that is cancelled (a view going
        // away) does not leave the connection half made.
        let task = Task { await self.performConnect(id: id) }
        connecting[id] = task
        await task.value
        connecting[id] = nil
    }

    /// Asks a server that is already live whether it still answers, with the
    /// object that is already there: it holds the newest sign-in there is.
    private func check(_ live: any MediaServer, id: UUID, descriptor: ServerDescriptor) async {
        let instance = ObjectIdentifier(live)
        // Still the one in use, for the same saved server, after the wait.
        func current() -> Int? {
            guard let index = connections.firstIndex(where: { $0.id == id }),
                  connections[index].descriptor == descriptor,
                  let now = servers[id], ObjectIdentifier(now) == instance
            else { return nil }
            return index
        }
        // "Connecting" only when it was not connected: a check of a server
        // that is working must not blank every screen that draws from it.
        let wasConnected = current().map { connections[$0].status.isConnected } ?? false
        if let index = current(), !wasConnected {
            connections[index].status = .connecting
        }
        // First, by which address: a check is what follows a server that
        // stopped answering, and the other address may be why.
        if descriptor.homeURL != nil {
            await settleRoute(of: live, id: id, announce: true)
        }
        do {
            try await live.authenticate()
            let libraries = try await live.libraries()
            let capabilities = await live.capabilities
            guard let index = current() else { return }
            connections[index].status = .connected(at: Date())
            connections[index].capabilities = capabilities
            connections[index].libraries = libraries
            if !wasConnected { onServerConnected?(descriptor.kind) }
        } catch {
            guard let index = current() else { return }
            connections[index].status = .failed(
                (error as? ServerError) ?? .network(detail: error.localizedDescription)
            )
            if (error as? ServerError)?.isAuthenticationFailure == true {
                onSignInNeeded?(connections[index])
            }
        }
    }

    private func performConnect(id: UUID) async {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        let descriptor = connections[index].descriptor

        if let live = servers[id] {
            await check(live, id: id, descriptor: descriptor)
            return
        }

        guard let credential = try? credentials.credential(for: id) else {
            connections[index].status = .failed(.notAuthenticated)
            onSignInNeeded?(connections[index])
            return
        }

        connections[index].status = .connecting

        let gate = CommitGate()
        gate.openGate()
        adopt(gate, for: id)
        let server = serverFactory(
            descriptor,
            credential,
            { [credentials] updated in
                Self.saveRenewal(updated, for: id, kind: descriptor.kind, in: credentials, through: gate)
            }
        )

        // **By id after every `await`, never by the index** (pre-submission
        // hardening CC1). Connecting can wait two minutes for an unreachable
        // server, and the listener can remove it, or sign in elsewhere, in the
        // meantime: the stale index then wrote past the end of the array (a
        // trap) or onto the other server's row, and a success put a removed
        // server back among the live ones.
        do {
            await watchSignIn(of: server)
            let (route, homeWasSlow) = await chooseRoute(for: descriptor, within: Self.connectPatience)
            server.follow(route)
            // Whatever comes of connecting: the home address may be the only
            // one that works from here.
            if homeWasSlow { askAgainLater() }
            try await server.authenticate()
            let libraries = try await server.libraries()
            let capabilities = await server.capabilities
            guard let current = connections.firstIndex(where: { $0.id == id }),
                  connections[current].descriptor == descriptor,
                  renewalGates[id] === gate
            else { return }
            install(server, for: id)
            routes[id] = descriptor.homeURL == nil ? nil : route
            publishSigners()
            connections[current].status = .connected(at: Date())
            connections[current].capabilities = capabilities
            connections[current].libraries = libraries
            onServerConnected?(descriptor.kind)
        } catch {
            guard let current = connections.firstIndex(where: { $0.id == id }),
                  renewalGates[id] === gate
            else { return }
            connections[current].status = .failed(
                (error as? ServerError) ?? .network(detail: error.localizedDescription)
            )
            if (error as? ServerError)?.isAuthenticationFailure == true {
                onSignInNeeded?(connections[current])
            }
        }
    }

    /// Reads the certificate a server is presenting, without trusting it.
    ///
    /// Called only after a connection failed with `.untrustedCertificate`, so the
    /// setup screen can show the user the fingerprint they would be pinning
    /// instead of offering a bare "trust anyway" switch. Nothing here changes
    /// what the app trusts.
    public func inspectCertificate(at baseURL: URL) async -> UntrustedCertificateInfo? {
        await PlatformHTTP.inspectCertificate(url: Self.normalise(baseURL))
    }

    public func remove(id: UUID) {
        renewalGates.removeValue(forKey: id)?.close()
        try? credentials.delete(for: id)
        uninstall(id)
        routes[id] = nil
        publishSigners()
        connections.removeAll { $0.id == id }
        saveDescriptors(connections.map(\.descriptor))
        // The download resume data, the one copy of the sign-in kept outside
        // the Keychain: a resumable transfer's record is its signed request.
        onServerRemoved?(id)

        // **The call `LibraryCache.removeAll(forServer:)` was written for and
        // never got.** Its own doc comment says "for when it is disconnected";
        // nothing called it, from anywhere, so signing out left every cached
        // page for that server on disk indefinitely — `LibraryCache` has no
        // eviction of its own, only a staleness check that runs when something
        // asks for a page.
        //
        // That is worse than clutter, because a `ServerDescriptor.id` is the
        // *library's* identity and is deliberately preserved across a
        // re-sign-in (§3.53). So pointing the same entry at a different server
        // — a new Navidrome, a restored backup, someone else's library — reuses
        // the id, and the browse pages of the old library were still filed
        // under it. Nothing would have failed; the wrong albums would simply
        // have been on screen until each page aged out.
        //
        // Unstructured because it is a directory sweep and nothing waits on it:
        // the entry is already gone from `connections` above, so nothing can
        // read those pages between here and the sweep finishing.
        Task { await LibraryCache().removeAll(forServer: id) }
    }

    // MARK: - Construction

    private static func makeServer(
        descriptor: ServerDescriptor,
        credential: ServerCredential,
        credentialUpdated: @escaping @Sendable (ServerCredential) -> Void = { _ in }
    ) -> any MediaServer {
        switch descriptor.kind {
        case .navidrome:
            NavidromeServer(descriptor: descriptor, credential: credential)
        case .audiobookshelf:
            AudiobookshelfServer(
                descriptor: descriptor,
                credential: credential,
                credentialUpdated: credentialUpdated
            )
        }
    }

    /// Strips a trailing slash and any path so URL building has one shape to
    /// reason about. Users paste `https://music.example.com/` about as often as
    /// they paste it clean.
    public static func normalise(_ url: URL) -> URL {
        var string = url.absoluteString
        while string.hasSuffix("/") {
            string.removeLast()
        }
        return URL(string: string) ?? url
    }

    /// Whether what was typed as an address has a credential in it:
    /// `user:password@host`, or a token in its query.
    ///
    /// **Foundation sends `user:password@` as HTTP Basic, pre-emptively**
    /// (measured 2026-10-03: the request went out with `Authorization: Basic`
    /// and no challenge before it). So typing one "worked" for a server behind
    /// a proxy with Basic auth, and put that password, in plain text, into the
    /// saved address: `UserDefaults`, which is a plist in every backup, the
    /// setup form when it was reopened, and every stream and cover URL the
    /// address was the base of. The Keychain is the only place a password
    /// goes, so the address is refused, and the setup screen says why.
    public static func addressCarriesCredentials(_ input: String) -> Bool {
        guard let url = schemedURL(input) else { return false }
        return CredentialRedaction.carriesCredentials(url)
    }

    /// Parses what a user typed into a usable base URL.
    ///
    /// Bare hosts get `https://` rather than `http://`: defaulting to plaintext
    /// would quietly downgrade anyone who has TLS set up correctly. An address
    /// with a credential in it is refused: see `addressCarriesCredentials`.
    public static func parseBaseURL(_ input: String) -> URL? {
        guard let url = schemedURL(input), let host = url.host(), !host.isEmpty,
              !CredentialRedaction.carriesCredentials(url),
              // **An address is a scheme, a host, a port and a path, and
              // nothing else** (pre-submission hardening TR3). Any scheme was
              // taken (`ftp://`, `file://`), and a query or a fragment was
              // kept: a query is copied onto every request, stream and cover
              // URL made from the address, and saved in plain text with it, so
              // `?api_key=…` under any name `CredentialRedaction` does not know
              // went everywhere `user:password@` used to (K7).
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.query() == nil, url.fragment() == nil,
              !ServerOrigin.hasDotSegments(url),
              hasUsablePort(url)
        else { return nil }
        return normalise(url)
    }

    /// Whether the port, if one is written, is one a server can listen on.
    ///
    /// **Foundation reads `:4533443` as a port and says nothing** (and reads
    /// one too long for an integer as no port at all), so a slip of the
    /// finger was an address that parsed. At sign-in that was only a slower
    /// failure. In the address at home it was kept, as an address where
    /// nothing answers "just now", for good: found by photographing the
    /// field, 2026-12-26.
    static func hasUsablePort(_ url: URL) -> Bool {
        let text = url.absoluteString
        guard let start = text.range(of: "://")?.upperBound else { return false }
        let authority = text[start...].prefix { $0 != "/" }
        // Past the bracket of an IPv6 literal, whose own colons are not a port's.
        let afterHost = authority.lastIndex(of: "]").map { authority[authority.index(after: $0)...] } ?? authority[...]
        guard let colon = afterHost.lastIndex(of: ":") else { return true }
        let port = afterHost[afterHost.index(after: colon)...]
        // Nothing after the colon is the scheme's own port, and is allowed.
        guard !port.isEmpty else { return true }
        guard port.count <= 5, port.allSatisfy(\.isASCII), let number = Int(port) else { return false }
        return (1...65535).contains(number)
    }

    private static func schemedURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)")
    }

    // MARK: - Persistence

    /// The server list as saved, read without a store. For `PinnedHosts`,
    /// which has to know the pins before any store exists (a background
    /// relaunch), and so cannot wait for the main actor.
    nonisolated static func savedDescriptors(in defaults: any KeyValueStore) -> [ServerDescriptor] {
        guard let data = defaults.data(forKey: descriptorsKey) else { return [] }
        return (try? JSONDecoder().decode([ServerDescriptor].self, from: data)) ?? []
    }

    private func loadDescriptors() -> [ServerDescriptor] {
        let loaded = Self.savedDescriptors(in: defaults)

        // **An address an older build saved with `user:password@` in it** keeps
        // that password in plain text in a backed-up plist until something
        // rewrites the list (§3.73). Taken out here, keeping the server's id:
        // it is the key every download, position and saved queue is filed
        // under (§3.53). Whoever relied on it for a proxy's Basic auth is asked
        // to sign in again, which now says why such an address is refused.
        let cleaned = loaded.map { descriptor -> ServerDescriptor in
            guard CredentialRedaction.carriesCredentials(descriptor.baseURL) else { return descriptor }
            var clean = descriptor
            clean.baseURL = Self.normalise(CredentialRedaction.redacting(descriptor.baseURL))
            return clean
        }
        if cleaned != loaded, let encoded = try? JSONEncoder().encode(cleaned) {
            defaults.set(encoded, forKey: Self.descriptorsKey)
            ServerLog.connection.info("Took a password out of a saved server address")
        }
        return cleaned
    }

    private func saveDescriptors(_ descriptors: [ServerDescriptor]) {
        guard let data = try? JSONEncoder().encode(descriptors) else { return }
        defaults.set(data, forKey: Self.descriptorsKey)
        // Every path that adds, edits or removes a server ends here, which
        // makes it the one place the pin registry cannot be forgotten.
        publishCertificatePins()
        // By what was just saved: `commit` comes here before `connections`
        // has the new server in it.
        publishRequestHeaders(descriptors)
    }
}
