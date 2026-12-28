import Foundation

/// A configured connection to one server. Holds no secret — credentials live in
/// the Keychain, keyed by `id`.
public struct ServerDescriptor: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let kind: ServerKind
    /// What the user calls this server.
    public var displayName: String
    /// Scheme, host and port. No trailing slash, no path.
    public var baseURL: URL
    public var username: String
    /// SHA-256 of the server's leaf certificate, for self-signed setups.
    /// `nil` means standard trust evaluation applies. See `ServerTrust`.
    public var pinnedCertificateSHA256: String?
    public var addedAt: Date
    /// A second address for the same server, on the listener's own network:
    /// used whenever it answers, and `baseURL` the rest of the time (1.4,
    /// `ServerRoute`). Same shape as `baseURL`. `nil` for a server with one
    /// address, which is every server saved before 1.4: both of these are
    /// optional so that list still decodes.
    public var homeURL: URL?
    /// The pin for `homeURL`, which may present a different certificate from
    /// `baseURL`: a self-signed one at home and a public one outside is the
    /// usual arrangement.
    public var homePinnedCertificateSHA256: String?

    public init(
        id: UUID = UUID(),
        kind: ServerKind,
        displayName: String,
        baseURL: URL,
        username: String,
        pinnedCertificateSHA256: String? = nil,
        addedAt: Date = Date(),
        homeURL: URL? = nil,
        homePinnedCertificateSHA256: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.baseURL = baseURL
        self.username = username
        self.pinnedCertificateSHA256 = pinnedCertificateSHA256
        self.addedAt = addedAt
        self.homeURL = homeURL
        self.homePinnedCertificateSHA256 = homePinnedCertificateSHA256
    }

    /// Every address this server is known at, the home one first: the order
    /// they are preferred in.
    public var addresses: [URL] { [homeURL, baseURL].compactMap { $0 } }

    /// The pins this server records, each for its own host and port and no
    /// other.
    public var pins: [PinScope: String] {
        var pins: [PinScope: String] = [:]
        if let scope = PinScope(url: baseURL), let fingerprint = pinnedCertificateSHA256 {
            pins[scope] = fingerprint
        }
        if let homeURL, let scope = PinScope(url: homeURL), let fingerprint = homePinnedCertificateSHA256 {
            pins[scope] = fingerprint
        }
        return pins
    }
}

/// Where a server's requests go, of the addresses it is known at.
///
/// **One live object for each saved server, whichever address it is reached
/// by** (§3.105): an Audiobookshelf sign-in is one rotating refresh token, so
/// a second object made for the second address would be refused later, or
/// would have the first refused. The object stays and its route moves.
///
/// `ServerStore` decides (`AddressProbe`, `ServerStore.settleRoute`); a server
/// is only ever told.
public struct ServerRoute: Hashable, Sendable {
    /// Where requests go now. One of `addresses`.
    public let active: URL
    /// Every address the server is known at.
    public let addresses: [URL]
    /// The pins recorded for those addresses.
    public let pins: [PinScope: String]

    /// The route a descriptor starts on: its main address, which is the one
    /// that is meant to answer anywhere.
    public init(_ descriptor: ServerDescriptor) {
        self.init(descriptor, active: descriptor.baseURL)
    }

    /// - Parameter active: used only if it is one of the descriptor's
    ///   addresses: a route never leaves the server it was made for.
    public init(_ descriptor: ServerDescriptor, active: URL) {
        addresses = descriptor.addresses
        self.active = addresses.contains(active) ? active : descriptor.baseURL
        pins = descriptor.pins
    }

    public var isAtHome: Bool { addresses.count > 1 && active == addresses.first }

    /// `url` moved to the address in use, if it is under any of this server's
    /// addresses, and `nil` if it is not this server's at all.
    ///
    /// A cover's address is written into a cached page, a saved queue and a
    /// download's record when it is first seen, and a stream's into the
    /// player, so each names whichever address was in use then. Moved here,
    /// at the moment it is fetched, none of them has to be found and rewritten
    /// when the listener walks out of the house.
    public func rebased(_ url: URL) -> URL? {
        if ServerOrigin.contains(url, base: active) { return url }
        for address in addresses where address != active {
            if let moved = ServerOrigin.rebase(url, from: address, to: active) { return moved }
        }
        return nil
    }

    /// The longest of this server's addresses that `url` is under, as a
    /// length: for choosing between two servers on one host.
    func depth(containing url: URL) -> Int? {
        addresses.filter { ServerOrigin.contains(url, base: $0) }.map { $0.path().count }.max()
    }
}

/// A top-level collection on a server.
public struct RemoteLibrary: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let kind: MediaKind
    public let itemCount: Int?
    /// When this library's owner has said an item counts as finished.
    ///
    /// `nil` for a server with no such setting — Subsonic has none — which is
    /// not the same as the default rule, and is why this is optional rather
    /// than defaulted here.
    public let finishRule: FinishRule?

    public init(
        id: String,
        name: String,
        kind: MediaKind,
        itemCount: Int? = nil,
        finishRule: FinishRule? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.itemCount = itemCount
        self.finishRule = finishRule
    }
}

/// Audio quality for a stream or download.
public enum StreamQuality: Hashable, Codable, Sendable {
    /// Whatever the file already is. Always correct; sometimes large.
    case original
    /// Ask the server to re-encode. Ignored by servers that cannot.
    case transcoded(maxBitRateKbps: Int, format: String?)

    public static let standard = StreamQuality.transcoded(maxBitRateKbps: 192, format: "mp3")

    /// What to ask for when the file itself will not play on this device:
    /// an MP3 at 320 kbps, the one format every Subsonic server converts to
    /// out of the box (`AudioQuality.needsConversionToPlay`).
    public static let playable = StreamQuality.transcoded(maxBitRateKbps: 320, format: "mp3")
}

public enum SearchScope: Hashable, Sendable {
    case all
    case kind(MediaKind)
}

/// What to browse, and where in it.
public struct BrowseRequest: Hashable, Sendable {
    public enum Target: Hashable, Sendable {
        case libraryRoot(libraryID: String)
        case artists
        case artist(id: String)
        case album(id: String)
        case playlists
        case playlist(id: String)
        case recentlyAdded(kind: MediaKind)
        case recentlyPlayed(kind: MediaKind)
        case favourites(kind: MediaKind)
        case inProgress(kind: MediaKind)
        case podcast(id: String)
        /// Everyone credited on a book in the audiobook library.
        case authors
        case author(id: String)
        case series
        case seriesBooks(id: String)
        /// Newest episodes across every show, merged into one list.
        ///
        /// A shelf of shows is a shelf of things that cannot be played; the
        /// episode is the unit a listener actually wants.
        case latestEpisodes
        /// Every genre the music library's tags name (1.3).
        case genres
        /// The albums of one genre, by the genre's name: Subsonic has no id
        /// for one.
        case genre(name: String)
    }

    public let target: Target
    public let offset: Int
    public let limit: Int
    /// How the server should order the results.
    ///
    /// **Server-side, never applied to what has arrived.** The Library pages,
    /// so sorting the loaded entries would order the first two hundred albums
    /// and then append the next two hundred underneath in their own order — an
    /// answer that is wrong in a way that only appears once someone scrolls,
    /// which is this codebase's whole failure mode. A server that cannot honour
    /// a sort says so through `LibrarySort.isSupported` and the option is not
    /// offered.
    public let sort: LibrarySort

    public init(
        target: Target,
        offset: Int = 0,
        limit: Int = 100,
        sort: LibrarySort = .recentlyAdded
    ) {
        self.target = target
        self.offset = offset
        self.limit = limit
        self.sort = sort
    }
}

/// A browsable entry. Not every entry is playable — an artist is a folder.
public struct MediaEntry: Hashable, Codable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable {
        case artist
        case album
        case track
        case playlist
        case book
        case podcast
        case episode
        /// An audiobook author. Distinct from `artist`: it is browsed through a
        /// different target, and conflating the two would mean a music adapter
        /// being asked for something it has no endpoint for.
        case author
        /// A book series, such as a trilogy.
        case series
        /// A music genre: a shelf of albums, opened like an artist, with
        /// nothing of its own to play (1.3).
        case genre
    }

    /// `var` for `refiled(onto:)` alone — see the note on `MediaID.serverID`.
    public var id: MediaID
    public let role: Role
    public let title: String
    public let subtitle: String?
    /// `var` for the same reason `id` is: `.remote` carries a `MediaID` of its
    /// own, so re-filing an entry and forgetting this one would leave a resumed
    /// queue drawing its covers through a server that no longer exists.
    public var artwork: ArtworkRef
    public let duration: TimeInterval?
    /// Track number, episode number, or position in a playlist.
    public let ordinal: Int?
    /// How many things are inside, when the server can say.
    ///
    /// **`nil` is "not known", never "none".** A Navidrome *smart* playlist
    /// reports `songCount: 0` from `getPlaylists.view` until something asks for
    /// its contents — the rules are only evaluated on demand, and the result is
    /// cached until the `validUntil` the server sends back. Taking that 0
    /// literally is what made every smart playlist read "0 tracks" in the
    /// library while holding two hundred. Measured against a real Navidrome:
    /// 18 of 24 playlists were smart, and each reported 0 until asked.
    public let childCount: Int?
    /// `var` so `settingFavourite` can copy memberwise. It was `let`, which
    /// forced the hand-written copy below, which is what silently dropped every
    /// field added after it — see that method.
    public var isFavourite: Bool
    /// The server will not accept edits to this. Navidrome sets it on smart
    /// playlists (whose contents are a query, not a list) and on playlists
    /// owned by somebody else. Offering "Remove from playlist" on one produces
    /// a request the server refuses, so the controls are hidden instead.
    public let isReadOnly: Bool
    /// When this was published. Only podcasts set it, and it is what lets
    /// episodes from different shows be merged into one newest-first shelf.
    public let publishedAt: Date?
    /// The remote id of the artist or author this belongs to, when the server
    /// says. `nil` is "not known", never "none" — Subsonic omits `artistId` on
    /// compilations, and inferring one from the name would send "Go to artist"
    /// to whichever artist happened to share it.
    public let parentID: String?
    /// The file's format and numbers, for the quality badge. Only ever set on a
    /// `.track` — an album or a playlist has as many qualities as it has
    /// members, and `AudioQuality.collectionTier(of:)` is how those become one
    /// answer. `nil` means the server did not say, which is not the same as
    /// "ordinary": a plain Subsonic server omits the OpenSubsonic fields
    /// entirely, and no badge is the honest rendering of that.
    public let quality: AudioQuality?
    /// The album a track comes from, when the server says. Only Navidrome
    /// tracks set it. The mini player shows it under the title, because a
    /// track's artist line on a cast recording or a compilation can name a
    /// dozen people. A `var` set after construction, so no existing call site
    /// gains a defaulted parameter it could silently drop.
    public var album: String?
    /// The remote id of that album, when the server says: what lets the
    /// player's title open the album a track is on. Set after construction,
    /// like `album`. `nil` is "not known".
    public var albumID: String?
    /// How loud the server says a track is (`VolumeLevelling`). Set after
    /// construction, like `album`. `nil` is "not said".
    public var replayGain: ReplayGain?

    public init(
        id: MediaID,
        role: Role,
        title: String,
        subtitle: String? = nil,
        artwork: ArtworkRef = .none,
        duration: TimeInterval? = nil,
        ordinal: Int? = nil,
        childCount: Int? = nil,
        isFavourite: Bool = false,
        publishedAt: Date? = nil,
        parentID: String? = nil,
        isReadOnly: Bool = false,
        quality: AudioQuality? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.subtitle = subtitle
        self.artwork = artwork
        self.duration = duration
        self.ordinal = ordinal
        self.childCount = childCount
        self.isFavourite = isFavourite
        self.publishedAt = publishedAt
        self.parentID = parentID
        self.isReadOnly = isReadOnly
        self.quality = quality
    }

    /// Whether tapping this plays something or opens a list.
    public var isPlayable: Bool {
        switch role {
        case .track, .book, .episode: true
        case .artist, .album, .playlist, .podcast, .author, .series, .genre: false
        }
    }

    /// The same entry with its star set.
    ///
    /// Here rather than at each call site because the call sites spelled the
    /// copy out by hand, field by field, and every field added to this type
    /// since has been silently dropped by them — a favourited podcast episode
    /// lost its `publishedAt`, which is the only thing the newest-first shelf
    /// sorts on. A memberwise copy cannot forget a field; a hand-written one
    /// forgets every field added after it was written.
    ///
    /// **And this was itself a hand-written copy**, which is the same trap one
    /// level up: adding `isReadOnly` to this type would have been dropped by
    /// the very method whose doc comment warns about dropping fields. Now it
    /// copies `self` and changes the one field, which cannot go stale.
    public func settingFavourite(_ isFavourite: Bool) -> MediaEntry {
        var copy = self
        copy.isFavourite = isFavourite
        return copy
    }

    /// The same entry, addressed through a server whose local id has changed.
    ///
    /// **Two ids, not one.** `artwork` is `.remote(MediaID)` for anything
    /// Audiobookshelf browsed, and it carries the same dead `serverID` — a
    /// resumed queue that re-filed only `id` would play but show no covers,
    /// because `ServerStore.artworkURL` resolves `.remote` through
    /// `server(id: id.serverID)` and would find nothing. Same shape as §3.45.
    ///
    /// Copies `self` rather than rebuilding, for the reason spelled out on
    /// `settingFavourite`.
    public func refiled(onto serverID: UUID) -> MediaEntry {
        var copy = self
        copy.id = id.onServer(serverID)
        if case let .remote(cover) = artwork {
            copy.artwork = .remote(cover.onServer(serverID))
        }
        return copy
    }

    /// The entry for a podcast episode's own show, derived without a server
    /// round trip: an episode's `MediaID.remoteID` **is** the show's item id
    /// (`subID` is the episode), and its artwork already points at the show's
    /// own cover — both true by construction in every adapter that builds an
    /// episode entry. `nil` for anything that isn't an episode.
    public var podcastShowEntry: MediaEntry? {
        guard role == .episode else { return nil }
        return MediaEntry(
            id: MediaID(serverID: id.serverID, kind: id.kind, remoteID: id.remoteID),
            role: .podcast,
            title: subtitle ?? title,
            artwork: artwork
        )
    }
}

public struct BrowsePage: Hashable, Codable, Sendable {
    public let entries: [MediaEntry]
    public let offset: Int
    /// `nil` when the server does not say. Do not assume it means zero.
    public let totalCount: Int?
    public let hasMore: Bool
    /// **How far the server's own list was advanced to produce `entries`** —
    /// which is not `entries.count` whenever the adapter dropped something.
    ///
    /// The next page's offset has to be counted in the server's terms, not in
    /// rows that reached the screen. An adapter that filters (Audiobookshelf
    /// drops e-books and items the server marks missing) returns fewer entries
    /// than it consumed, and a caller advancing by `entries.count` then asks
    /// for a window it has already seen: the same page comes back, is filtered
    /// the same way, and the offset never moves. A page filtered away entirely
    /// pins it — the rest of the library becomes unreachable, and
    /// `fullBrowse`'s `!entries.isEmpty` guard reads it as the end of the
    /// library and stops, so "download this series" would quietly download a
    /// prefix.
    ///
    /// Defaults to `entries.count`, which is right for every adapter that does
    /// not filter, so no existing construction site had to change.
    public let consumedCount: Int
    /// The cover of the thing these are the contents of, **as the server has
    /// it now**, where the server said so with the contents. `nil` means it
    /// did not, which is every page but a Navidrome playlist's.
    ///
    /// A playlist's cover is made from its songs, and Navidrome names each
    /// version of it differently (`pl-<id>_<stamp>`). The entry a page was
    /// opened from carries the name it had when the list was fetched, so a
    /// playlist made a minute ago and filled since went on showing the
    /// server's blank disc: the picture for the old name, correctly cached
    /// (seen in the tour's new playlist, 2026-12-27).
    public let parentArtwork: ArtworkRef?

    public init(
        entries: [MediaEntry],
        offset: Int,
        totalCount: Int? = nil,
        hasMore: Bool,
        consumedCount: Int? = nil,
        parentArtwork: ArtworkRef? = nil
    ) {
        self.entries = entries
        self.offset = offset
        self.totalCount = totalCount
        self.hasMore = hasMore
        self.consumedCount = consumedCount ?? entries.count
        self.parentArtwork = parentArtwork
    }

    /// The same page, saying what its parent's cover is.
    public func with(parentArtwork: ArtworkRef?) -> BrowsePage {
        BrowsePage(
            entries: entries,
            offset: offset,
            totalCount: totalCount,
            hasMore: hasMore,
            consumedCount: consumedCount,
            parentArtwork: parentArtwork
        )
    }

    /// The cover a page about `entry` should draw: the server's newer one
    /// when this page names one that differs, and otherwise nothing new.
    public func newerArtwork(than entry: MediaEntry) -> ArtworkRef? {
        guard let parentArtwork, parentArtwork != .none, parentArtwork != entry.artwork else { return nil }
        return parentArtwork
    }

    public static let empty = BrowsePage(entries: [], offset: 0, totalCount: 0, hasMore: false)
}

public struct SearchResults: Hashable, Codable, Sendable {
    public let entries: [MediaEntry]
    /// The groups the server stopped short in: a whole page came back, so
    /// `MediaServer.search(_:more:offset:)` may find more. Empty for a server
    /// that answers a search whole.
    public let more: Set<SearchLayout.Group>

    public init(entries: [MediaEntry], more: Set<SearchLayout.Group> = []) {
        self.entries = entries
        self.more = more
    }

    public static let empty = SearchResults(entries: [])
}

/// A position the server knows about.
public struct RemoteProgress: Hashable, Codable, Sendable {
    public let id: MediaID
    public let position: TimeInterval
    public let duration: TimeInterval?
    public let isFinished: Bool
    public let updatedAt: Date

    public init(id: MediaID, position: TimeInterval, duration: TimeInterval?, isFinished: Bool, updatedAt: Date) {
        self.id = id
        self.position = position
        self.duration = duration
        self.isFinished = isFinished
        self.updatedAt = updatedAt
    }
}

/// A position we want the server to know about.
public struct LocalProgress: Hashable, Codable, Sendable {
    public let id: MediaID
    public let position: TimeInterval
    public let duration: TimeInterval?
    public let isFinished: Bool
    public let updatedAt: Date
    /// Seconds actually listened since the last report, for scrobbling.
    public let listenedSeconds: TimeInterval

    public init(
        id: MediaID,
        position: TimeInterval,
        duration: TimeInterval?,
        isFinished: Bool,
        updatedAt: Date,
        listenedSeconds: TimeInterval = 0
    ) {
        self.id = id
        self.position = position
        self.duration = duration
        self.isFinished = isFinished
        self.updatedAt = updatedAt
        self.listenedSeconds = listenedSeconds
    }
}

/// What can go wrong talking to a server.
///
/// Deliberately specific. "Something went wrong" is useless when the failure is
/// almost always one of: wrong password, wrong URL, server asleep, or a
/// self-signed certificate — and each wants a different next step from the user.
public enum ServerError: Error, Equatable, Sendable {
    case invalidURL(String)
    case notAuthenticated
    case credentialsRejected
    /// The server answered, but not the way this protocol does.
    case unsupportedServer(detail: String)
    /// TLS failed. Usually a self-signed certificate on a home LAN.
    case untrustedCertificate(host: String)
    /// The certificate the listener pinned for this server is not the one it
    /// presented: renewed, replaced, or someone in the middle. Told apart from
    /// `untrustedCertificate` because the two want opposite advice: one is a
    /// first meeting, and the other is a server that has changed since it was
    /// trusted.
    case certificateChanged(host: String)
    case network(detail: String)
    case httpStatus(code: Int, detail: String?)
    case decoding(detail: String)
    /// The server said no in its own vocabulary.
    case remote(code: Int, message: String)
    case notFound(MediaID)
    /// Reached a method a given adapter does not implement.
    case notSupported(capability: String)
    case cancelled
    /// Something in front of the server refused the request: a reverse proxy,
    /// a firewall or an access gateway, not the server's own sign-in. Told
    /// apart because the advice is the opposite: the listener's password is
    /// fine, and asking for it again cannot help.
    case gatewayRefused(GatewayRefusal)

    public var isAuthenticationFailure: Bool {
        switch self {
        case .credentialsRejected, .notAuthenticated: true
        case let .httpStatus(code, _): code == 401 || code == 403
        default: false
        }
    }

    /// Whether only the listener can fix this, on the server's own page:
    /// signing in again, or looking at a certificate that changed. A retry
    /// cannot help either, and offering one for a changed certificate would
    /// be offering to keep knocking on a door that may not be theirs.
    public var needsServerPage: Bool {
        if case .certificateChanged = self { return true }
        return isAuthenticationFailure
    }
}

/// How something in front of a server refused a request.
public enum GatewayRefusal: Equatable, Sendable {
    /// It asked for a password of its own (HTTP Basic, Digest and the like).
    case passwordPrompt
    /// A web page came back where the server's API should be: an access
    /// gateway's sign-in page, or a Wi-Fi network's own.
    case signInPage
    /// A 401 or 403 that did not come from the media server itself.
    case refused(status: Int)
}

extension ServerError: CustomStringConvertible {
    /// What a log may say about this error: its shape, never its words.
    ///
    /// Two dozen log lines print an error with `String(describing:)` and
    /// `privacy: .public`, and the synthesised description of a case prints its
    /// values: a host (`untrustedCertificate`, and every `network` sentence
    /// `ServerHTTPClient.translate` writes), a whole address (`invalidURL`), or
    /// the server's own words (`httpStatus`'s body, `remote`'s message). Any of
    /// those can name the listener's home, which `ServerLog` promises a public
    /// line never does. Shapes and codes are what a device log is read for;
    /// the request that failed is logged where it failed, with its `URLError`
    /// code. `decoding` keeps its detail, which is a `DecodingError`'s coding
    /// path and never a value.
    ///
    /// What a listener reads is `ServerErrorText`, which takes the values
    /// directly and is unaffected.
    public var description: String {
        switch self {
        case .invalidURL: "invalidURL"
        case .notAuthenticated: "notAuthenticated"
        case .credentialsRejected: "credentialsRejected"
        case .unsupportedServer: "unsupportedServer"
        case .untrustedCertificate: "untrustedCertificate"
        case .certificateChanged: "certificateChanged"
        case .network: "network"
        case let .httpStatus(code, _): "httpStatus(\(code))"
        case let .decoding(detail): "decoding(\(detail))"
        case let .remote(code, _): "remote(code: \(code))"
        case let .notFound(id): "notFound(\(id.kind.rawValue))"
        case let .notSupported(capability): "notSupported(\(capability))"
        case .cancelled: "cancelled"
        case let .gatewayRefused(refusal): "gatewayRefused(\(refusal))"
        }
    }
}

/// The one interface the rest of the app talks to.
///
/// Two adapters implement it — Subsonic/OpenSubsonic for Navidrome, the native
/// REST API for Audiobookshelf. Nothing above this protocol should ever branch
/// on which server it is talking to; it branches on `capabilities` instead.
public extension Dictionary where Key == MediaKind, Value == any MediaServer {
    /// Whether `other` is the very same server objects, for the same kinds.
    ///
    /// **By object, never by `id`.** A server's id is its descriptor's, which
    /// is the *library's* identity and is kept on purpose when the listener
    /// signs in again (§3.53); the object is the *session*, and signing in
    /// again makes a new one. Library and Search compared ids, so after "Sign
    /// in again" they went on asking the object that held the dead sign-in
    /// until the app was restarted (audit of 1.3, F2).
    func holdsTheSameServers(as other: [MediaKind: any MediaServer]) -> Bool {
        count == other.count && allSatisfy { kind, server in
            other[kind].map { ObjectIdentifier($0) == ObjectIdentifier(server) } ?? false
        }
    }
}

public protocol MediaServer: Actor {
    nonisolated var descriptor: ServerDescriptor { get }

    /// Where this server's requests go now, and every address it is known
    /// at. `ServerRoute(descriptor)` for a server with one address.
    nonisolated var route: ServerRoute { get }

    /// Moves this server to another of its addresses, or tells it about a
    /// home address added or removed since it was made. Only `ServerStore`
    /// calls this, and nothing else decides.
    nonisolated func follow(_ route: ServerRoute)
    var capabilities: ServerCapabilities { get async }

    /// The account the server says this session belongs to, where it says:
    /// an Audiobookshelf API key carries no name of its own. `nil` when the
    /// server was not asked or does not say.
    var signedInUsername: String? { get async }

    /// Establishes a session, or throws telling the user exactly what to fix.
    func authenticate() async throws

    /// What should be written to the Keychain after `authenticate` succeeds.
    ///
    /// Adapters differ, so the caller must not assume. Subsonic re-salts a token
    /// on every request and therefore needs the password kept. Audiobookshelf
    /// exchanges the password for a bearer token during login, and the password
    /// should be discarded at that point rather than stored for a session it can
    /// no longer be used to establish.
    var persistableCredential: ServerCredential { get async throws }

    /// Asks to be told when the server stops accepting the saved sign-in, for
    /// good: after any renewal has been tried and refused too. Only then can
    /// a screen say so while the app is open (§3.99).
    func onSignInRefused(_ handler: @escaping @Sendable (ServerError) -> Void)

    func libraries() async throws -> [RemoteLibrary]
    func browse(_ request: BrowseRequest) async throws -> BrowsePage
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults
    /// The next page of one group of a search, for Search's "Load more":
    /// `offset` is how many of that group the listener already has. Only asked
    /// for a group the first answer named in `SearchResults.more`.
    func search(_ query: String, more group: SearchLayout.Group, offset: Int) async throws -> SearchResults

    /// Resolves everything needed to play one item, including its `Timeline`.
    func playbackItem(for id: MediaID) async throws -> PlaybackItem

    /// The chapter marks for one item, without opening a play session.
    ///
    /// Separate from `playbackItem` because listing chapters and playing are
    /// different asks. A play session is a record the server keeps, and creating
    /// one every time somebody opens a book's page to see what is in it would
    /// fill their listening history with sessions of zero seconds. Servers with
    /// no chapters return nothing, which is not an error.
    func chapters(for id: MediaID) async throws -> [Chapter]

    /// A song's lyrics, or nil when the server has none for it or none at
    /// all. Only ever shown on the phone, never in the car.
    func lyrics(for id: MediaID) async throws -> Lyrics?

    /// Looks up a single entry by ID.
    ///
    /// Needed for "Continue listening": something you are part way through may
    /// be nowhere in a recently-added list, so its title and artwork have to be
    /// fetched directly.
    func entry(for id: MediaID) async throws -> MediaEntry

    /// What comes after this one, nearest first: the rest of a book's series,
    /// or the episodes a show published after it. Default: nothing.
    func following(_ id: MediaID) async throws -> [MediaEntry]

    /// Resolves from an entry a browse already returned.
    ///
    /// Adapters that can build a `PlaybackItem` from what browse gave them
    /// should override this and save the round trip. The default falls back to
    /// looking the item up by ID, so an adapter that cannot is still correct.
    func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem

    /// What a download is queued from: everything a manifest records, the
    /// parts, their lengths, the chapters, without starting to listen.
    ///
    /// Not `playbackItem(for:)` where the two differ. Audiobookshelf's
    /// `playbackItem` opens a listening session, one per device, so a
    /// download resolved through it closed the session another book was
    /// playing in. The default is `playbackItem(for:)`, for a server where
    /// resolving has no such effect.
    func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem

    /// `url` as a request this server will accept, or `nil` when `url` is not
    /// on this server's address.
    ///
    /// **The only way a URL that left an adapter acquires a credential**, and
    /// only for the request it is about to make: `PinnedURLSession.data(from:)`
    /// calls this through `SigningServers` at the moment of fetching. It is
    /// what lets `artworkURL(for:size:)` hand out an unsigned URL, which
    /// anything may keep. Refusing a URL on any other scheme, host, port or
    /// path is the point: a credential goes to the server it belongs to and
    /// nowhere else, whatever URL is put in front of it. Anything already in
    /// `url` that authenticates is replaced, so a URL an older build signed
    /// and saved is signed once, with what is current.
    func signedRequest(for url: URL) async -> URLRequest?

    /// A request for one part's audio.
    ///
    /// Auth goes in the **query string, not headers**. `AVURLAsset` has no
    /// supported way to attach headers, so anything the player must fetch has to
    /// carry its credentials in the URL. Both Subsonic and ABS allow this.
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest

    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest

    /// The timeline of an item already playing, with its stream URLs signed
    /// afresh, or `nil` when there is nothing to renew.
    ///
    /// For a server whose stream URLs carry a credential that expires, which
    /// is an Audiobookshelf that no longer issues its long-lived legacy token:
    /// its access token lasts an hour by default and is refused in a URL once
    /// it has expired, so a long book's audio would stop part way through. Every
    /// other server returns `nil`, and nothing changes for it.
    func refreshedTimeline(for item: PlaybackItem) async throws -> Timeline?

    /// Playback of `id` has ended: anything the server keeps open for it can
    /// be closed. Only Audiobookshelf keeps anything (its listening session).
    func endListening(for id: MediaID) async

    /// A cover's URL, **unsigned**. Fetch it with `PinnedURLSession.data(from:)`,
    /// which signs it for that one request through `signedRequest(for:)`.
    ///
    /// It was signed here, and so every place that kept a cover URL kept the
    /// credential with it: download records, the saved queue, the artwork
    /// cache's file names, the system's URL cache (§3.73).
    func artworkURL(for id: MediaID, size: Int) async throws -> URL

    func fetchProgress(since: Date?) async throws -> [RemoteProgress]
    func pushProgress(_ progress: [LocalProgress]) async throws

    /// When this server considers each kind finished.
    ///
    /// Read from the server rather than assumed, so "marked as finished" means
    /// the same thing here as it does in the web player. Default: nothing, for
    /// a server with no such concept.
    func finishRules() async throws -> [MediaKind: FinishRule]
    func setFavourite(_ id: MediaID, favourite: Bool) async throws

    /// Records a completed play. Has a default no-op implementation; only
    /// servers whose `capabilities.recordsPlayCounts` is `true` need it.
    func scrobble(_ id: MediaID) async throws

    // MARK: - Bookmarks
    //
    // Gated by `capabilities.supportsBookmarks`. All three have default
    // implementations that refuse, so an adapter for a server without them adds
    // nothing.

    func bookmarks(for id: MediaID) async throws -> [Bookmark]
    func addBookmark(_ id: MediaID, at time: TimeInterval, title: String) async throws -> Bookmark
    func removeBookmark(_ id: MediaID, at time: TimeInterval) async throws

    // MARK: - Playlists
    //
    // Gated by `capabilities.supportsPlaylistEditing`. All three have default
    // implementations that refuse, so an adapter with no editable playlists
    // adds nothing.

    /// Creates a new, empty playlist and returns it as a browsable entry.
    func createPlaylist(name: String) async throws -> MediaEntry

    /// Appends a track to an existing playlist, server-side — visible to
    /// every other client the moment it succeeds.
    func addToPlaylist(_ playlistID: MediaID, trackID: MediaID) async throws

    /// Removes the entry at `songIndex` — the playlist's own 0-based order,
    /// **not** the track's id. A playlist can hold the same track more than
    /// once, and an id would remove the wrong occurrence, or all of them.
    func removeFromPlaylist(_ playlistID: MediaID, songIndex: Int) async throws

    /// Appends several tracks at once, in their order: an album, or whatever
    /// the listener picked. One request where the protocol allows it
    /// (`updatePlaylist` takes `songIdToAdd` any number of times); the
    /// default adds them one by one.
    func addToPlaylist(_ playlistID: MediaID, trackIDs: [MediaID]) async throws

    /// Gives a playlist the listener owns a new name, server-side.
    func renamePlaylist(_ playlistID: MediaID, to name: String) async throws

    /// Replaces a playlist's contents with `trackIDs`, in that order: how a
    /// reorder is done, since Subsonic has no move call (`createPlaylist`
    /// with `playlistId` rewrites the list). Positions, not ids: a track
    /// held twice is sent twice.
    func replacePlaylist(_ playlistID: MediaID, with trackIDs: [MediaID]) async throws

    /// Deletes a playlist the listener owns, from the server, for every
    /// client. The caller confirms first: there is no undo.
    func deletePlaylist(_ playlistID: MediaID) async throws

    /// The artist's best-known songs, by the artist's *name* (Subsonic's
    /// `getTopSongs` takes no id). Empty where the server has no source for
    /// it: Navidrome needs an agent such as Last.fm, and a plain library
    /// has none, so the page hides the row rather than showing an empty one.
    func topSongs(byArtistNamed name: String) async throws -> [MediaEntry]

    /// Artists like this one that the library holds (`getArtistInfo2`), for
    /// a row at the foot of an artist's page (1.3). Empty where the server
    /// has no source for it, and the row is hidden.
    func similarArtists(to artist: MediaID) async throws -> [MediaEntry]

    /// Songs picked at random across the library (`getRandomSongs`), for
    /// Shuffle all. Refused where the server has no such call.
    func randomSongs(count: Int) async throws -> [MediaEntry]

    /// The same, from one genre: what Play means on a genre's page, where
    /// "every album in order" could be six hundred of them (1.3).
    func randomSongs(count: Int, genre: String) async throws -> [MediaEntry]

    /// Songs like `id` (a song's or an artist's), for a radio: Subsonic's
    /// `getSimilarSongs2`, which Navidrome answers from its agent and from
    /// the library's own tags. Empty when the server knows nothing similar,
    /// which the caller says rather than playing nothing.
    func similarSongs(to id: MediaID, count: Int) async throws -> [MediaEntry]

    // MARK: - Adding and removing podcasts (1.3 F10)
    //
    // A subscription is a show added to the server, so every device has it.
    // Gated by `capabilities.canAddPodcasts`; every one has a default that
    // refuses, so a music server adds nothing.

    /// What this account may do about podcasts, and the libraries a show
    /// can go into.
    func podcastAccess() async throws -> PodcastAccess

    /// Searches the podcast directory **through the server**: the phone
    /// never asks the directory itself.
    func searchPodcastDirectory(_ term: String, region: String?) async throws -> [PodcastDirectoryResult]

    /// The shows a library already has, for marking a result as subscribed.
    func subscribedPodcasts(inLibrary libraryID: String) async throws -> [SubscribedPodcast]

    /// A feed as the server reads it: the show and its episodes.
    func podcastFeed(at url: URL) async throws -> PodcastFeed

    /// Adds the show to the server and returns it as a browsable entry.
    func subscribe(to request: PodcastSubscription) async throws -> MediaEntry

    /// Asks the server to fetch these episodes of a show it has, to its own
    /// disk. Returns once asked, not once fetched.
    func fetchEpisodes(_ episodes: [PodcastFeed.Episode], of show: MediaID) async throws

    /// Removes a show from the server, for everyone on its library. Never
    /// its files. The caller confirms first.
    func unsubscribe(from show: MediaID) async throws
}

public extension MediaServer {
    var signedInUsername: String? { get async { nil } }

    nonisolated var id: UUID { descriptor.id }
    nonisolated var kind: ServerKind { descriptor.kind }

    func onSignInRefused(_ handler: @escaping @Sendable (ServerError) -> Void) {}

    func following(_ id: MediaID) async throws -> [MediaEntry] { [] }

    /// A server that answers a search whole has no next page.
    func search(_ query: String, more group: SearchLayout.Group, offset: Int) async throws -> SearchResults {
        .empty
    }

    /// Everything inside a container, paging until the server runs out.
    ///
    /// **On the protocol because there were three copies of this question and
    /// only one of them had been answered.** `MusicLibraryStore` grew a paging
    /// version after a single `limit: 500` was found silently returning a
    /// prefix — "download this show" fetched the first 500 episodes and
    /// reported success. `HomeStore.children(of:)` and
    /// `SearchStore.children(of:)` were written afterwards as deliberately
    /// thinner copies and are both the *unfixed* shape: one request, `limit:
    /// 500`, `hasMore` discarded. Both are reachable from a long-press
    /// "Download" on a podcast show, which is exactly the gesture the original
    /// fault was reported against.
    ///
    /// Bounded rather than unbounded: this answers a single tap, and a server
    /// that keeps saying `hasMore` must not be able to hold that tap open.
    /// Reaching the bound is logged, because a truncated answer that says
    /// nothing is what this exists to replace.
    ///
    /// - Parameter pageSize: how much to ask for at a time. Larger than a
    ///   screenful because nothing here is being read — it is a list being
    ///   collected.
    /// - Parameter maximumEntries: the ceiling. Reaching it returns what was
    ///   collected with `hasMore` still `true`, so a caller can tell a complete
    ///   answer from a capped one.
    func fullBrowse(
        target: BrowseRequest.Target,
        pageSize: Int = 200,
        maximumEntries: Int = 5_000
    ) async throws -> BrowsePage {
        var collected: [MediaEntry] = []
        var known: Set<MediaID> = []
        var offset = 0
        // **The loop's other bound** (pre-submission hardening HS3). The count
        // grows only by new entries, so a server answering every request with
        // the same page while saying there is more held a tap open for ever:
        // a hundred thousand requests in the sweep's probe, still going.
        var requests = 0
        let maximumRequests = maximumEntries / max(pageSize, 1) * 2 + 2

        // **A playlist keeps its repeats** (§3.91). The same song twice is a
        // thing a playlist may hold, and its rows are addressed by position:
        // Remove sends the row's index to the server and Reorder sends the
        // whole list back. Dropping the second copy here made every index
        // after it one short, so Remove took out the wrong song, and Reorder
        // deleted the repeats from the server's playlist.
        let keepsRepeats: Bool
        if case .playlist = target { keepsRepeats = true } else { keepsRepeats = false }
        var previousPage: [MediaID] = []

        while collected.count < maximumEntries, requests < maximumRequests {
            requests += 1
            let page = try await browse(
                BrowseRequest(target: target, offset: offset, limit: pageSize)
            )
            // A library changing mid-fetch can repeat an entry across a page
            // boundary, and a duplicate here becomes a duplicate download.
            var added = 0
            if keepsRepeats {
                // Going round in circles is the same page twice, not a
                // repeated song.
                let ids = page.entries.map(\.id)
                if ids != previousPage || requests == 1 {
                    collected.append(contentsOf: page.entries)
                    added = page.entries.count
                }
                previousPage = ids
            } else {
                for entry in page.entries where known.insert(entry.id).inserted {
                    collected.append(entry)
                    added += 1
                }
            }
            // A page with entries and nothing new in it is a server going
            // round in circles; asking again would get the same page.
            if !page.entries.isEmpty, added == 0 {
                ServerLog.library.error("A page added nothing new; stopped browsing children")
                return BrowsePage(entries: collected, offset: 0, totalCount: nil, hasMore: true)
            }
            // `consumedCount`, not `entries.count` — an adapter that filtered
            // rows out read further than it returned, and advancing by the
            // shorter number re-reads the same window for ever. The
            // `consumedCount > 0` guard below is on the same footing: a page
            // filtered down to nothing is not the end of the library, and
            // treating it as one is the silent truncation this exists to stop.
            // See `BrowsePage.consumedCount`.
            offset += page.consumedCount

            guard page.hasMore, page.consumedCount > 0 else {
                return BrowsePage(
                    entries: collected,
                    offset: 0,
                    totalCount: page.totalCount,
                    hasMore: false
                )
            }
        }

        ServerLog.library.error(
            "Stopped browsing children at \(collected.count, privacy: .public); the server still reports more"
        )
        return BrowsePage(entries: collected, offset: 0, totalCount: nil, hasMore: true)
    }

    func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        try await playbackItem(for: entry.id)
    }

    func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem {
        try await playbackItem(for: entry)
    }

    /// Nothing to sign with: a server whose covers need no credential, such as
    /// the showcase's files, and every stand-in in the tests.
    func signedRequest(for url: URL) async -> URLRequest? { nil }

    nonisolated var route: ServerRoute { ServerRoute(descriptor) }
    nonisolated func follow(_ route: ServerRoute) {}

    /// A server whose stream URLs never expire has nothing to renew.
    func refreshedTimeline(for item: PlaybackItem) async throws -> Timeline? { nil }

    /// Nothing is kept open by a server with no listening sessions.
    func endListening(for id: MediaID) async {}

    func entry(for id: MediaID) async throws -> MediaEntry {
        throw ServerError.notSupported(capability: "single-entry lookup")
    }

    /// Nothing, for a server whose `capabilities.supportsChapters` is `false`.
    /// Empty rather than an error: a book with no chapter marks and a server
    /// that has no concept of them look the same to the screen showing them.
    func chapters(for id: MediaID) async throws -> [Chapter] { [] }

    /// None, for a server with no lyrics to offer: Audiobookshelf, and any
    /// Subsonic server without OpenSubsonic's `songLyrics` extension.
    func lyrics(for id: MediaID) async throws -> Lyrics? { nil }

    /// Records that an item was played through.
    ///
    /// Separate from `pushProgress` because it answers a different question.
    /// Progress is *where you stopped*, which Subsonic cannot store at all;
    /// a scrobble is *that you listened*, which is the only thing it can.
    /// Audiobookshelf needs no scrobble — its progress carries the same fact —
    /// so the default is to do nothing rather than to fail.
    func scrobble(_ id: MediaID) async throws {}

    func finishRules() async throws -> [MediaKind: FinishRule] { [:] }

    func bookmarks(for id: MediaID) async throws -> [Bookmark] { [] }

    func addBookmark(_ id: MediaID, at time: TimeInterval, title: String) async throws -> Bookmark {
        throw ServerError.notSupported(capability: "bookmarks")
    }

    func removeBookmark(_ id: MediaID, at time: TimeInterval) async throws {
        throw ServerError.notSupported(capability: "bookmarks")
    }

    func createPlaylist(name: String) async throws -> MediaEntry {
        throw ServerError.notSupported(capability: "playlists")
    }

    func addToPlaylist(_ playlistID: MediaID, trackID: MediaID) async throws {
        throw ServerError.notSupported(capability: "playlists")
    }

    func removeFromPlaylist(_ playlistID: MediaID, songIndex: Int) async throws {
        throw ServerError.notSupported(capability: "playlists")
    }

    func addToPlaylist(_ playlistID: MediaID, trackIDs: [MediaID]) async throws {
        for trackID in trackIDs {
            try await addToPlaylist(playlistID, trackID: trackID)
        }
    }

    func renamePlaylist(_ playlistID: MediaID, to name: String) async throws {
        throw ServerError.notSupported(capability: "playlists")
    }

    func replacePlaylist(_ playlistID: MediaID, with trackIDs: [MediaID]) async throws {
        throw ServerError.notSupported(capability: "playlists")
    }

    func deletePlaylist(_ playlistID: MediaID) async throws {
        throw ServerError.notSupported(capability: "playlists")
    }

    func topSongs(byArtistNamed name: String) async throws -> [MediaEntry] { [] }

    func similarArtists(to artist: MediaID) async throws -> [MediaEntry] { [] }

    func randomSongs(count: Int) async throws -> [MediaEntry] {
        throw ServerError.notSupported(capability: "random songs")
    }

    func randomSongs(count: Int, genre: String) async throws -> [MediaEntry] {
        throw ServerError.notSupported(capability: "random songs")
    }

    func similarSongs(to id: MediaID, count: Int) async throws -> [MediaEntry] {
        throw ServerError.notSupported(capability: "similar songs")
    }

    func podcastAccess() async throws -> PodcastAccess { .none }

    func searchPodcastDirectory(_ term: String, region: String?) async throws -> [PodcastDirectoryResult] {
        throw ServerError.notSupported(capability: "adding podcasts")
    }

    func subscribedPodcasts(inLibrary libraryID: String) async throws -> [SubscribedPodcast] { [] }

    func podcastFeed(at url: URL) async throws -> PodcastFeed {
        throw ServerError.notSupported(capability: "adding podcasts")
    }

    func subscribe(to request: PodcastSubscription) async throws -> MediaEntry {
        throw ServerError.notSupported(capability: "adding podcasts")
    }

    func fetchEpisodes(_ episodes: [PodcastFeed.Episode], of show: MediaID) async throws {
        throw ServerError.notSupported(capability: "adding podcasts")
    }

    func unsubscribe(from show: MediaID) async throws {
        throw ServerError.notSupported(capability: "removing podcasts")
    }
}
