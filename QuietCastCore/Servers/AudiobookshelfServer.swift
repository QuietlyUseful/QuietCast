import Foundation

/// Audiobookshelf, over its native REST API with a bearer token.
///
/// Phase 1 implements login, capability reporting and library listing. Books,
/// play sessions and multi-part timelines arrive in Phase 4; podcasts in Phase 5.
actor AudiobookshelfServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor

    private let http: ServerHTTPClient
    private var credential: ServerCredential
    private let credentialUpdated: @Sendable (ServerCredential) -> Void

    /// - Parameter credentialUpdated: called when a login exchanges a password
    ///   for a token, so the caller can persist the token and stop holding the
    ///   password.
    /// - Parameter protocolClasses: stand-ins for the network, for tests — the
    ///   same seam `NavidromeServer` has had since it was written, and which
    ///   this adapter did not, so nothing here could be exercised above the
    ///   JSON decoder. That is not a hypothetical gap: how many **play
    ///   sessions** a download opens is a property of this file and of nothing
    ///   else, and it could not be asked. `nil` in production.
    init(
        descriptor: ServerDescriptor,
        credential: ServerCredential,
        credentialUpdated: @escaping @Sendable (ServerCredential) -> Void = { _ in },
        protocolClasses: [AnyClass]? = nil
    ) {
        self.descriptor = descriptor
        self.credential = credential
        self.credentialUpdated = credentialUpdated
        http = ServerHTTPClient(descriptor: descriptor, protocolClasses: protocolClasses)
    }

    var capabilities: ServerCapabilities {
        get async { .audiobookshelf() }
    }

    // MARK: - Auth

    /// The tokens login exchanged the password for, **never the password**.
    /// Once login has exchanged it there is no reason to keep it, and keeping
    /// it would make the setup screen's promise false.
    ///
    /// **With the refresh token, when there is one.** This collapsed every
    /// credential to `.bearerToken(access)`, which threw the refresh token away
    /// at the moment of saving. Harmless while servers also send the
    /// long-lived legacy token, which 2.37.1 still does; on a server that
    /// withholds it the saved access token expired within the hour, nothing
    /// could renew it, and the listener was asked for their password again at
    /// the next launch. The refresh token belongs in the Keychain with the rest.
    var persistableCredential: ServerCredential {
        get async throws {
            switch credential {
            case .bearerToken, .audiobookshelfTokens:
                return credential
            case .password, .apiKey:
                throw ServerError.notAuthenticated
            }
        }
    }

    func authenticate() async throws {
        switch credential {
        case let .bearerToken(token):
            // Verify the token still works rather than assuming it does — ABS
            // tokens outlive the app but not forever.
            try await verify(token: token)
        case let .audiobookshelfTokens(access, _):
            do {
                try await verify(token: access)
            } catch let error as ServerError where error.isAuthenticationFailure {
                // Expected: access tokens are short-lived. Renew rather than
                // making the user sign in again.
                try await renewAccessToken(refusing: access)
            }
        case let .password(password):
            let response = try await login(password: password)
            credential = response.credential
            credentialUpdated(response.credential)
            await http.forgetCookies(named: Self.secretCookies)
        case .apiKey:
            throw ServerError.unsupportedServer(
                detail: CoreStrings.text("Audiobookshelf signs in with a username and password.")
            )
        }
    }

    /// Audiobookshelf's login response.
    ///
    /// Two shapes. Older servers return a long-lived `user.token`. Servers from
    /// 2.26 return a short-lived `user.accessToken` alongside a refresh token.
    ///
    /// The long-lived token is preferred when offered, because it needs no
    /// renewal machinery. An earlier version preferred `accessToken` and stored
    /// only that — so sign-in worked, then broke hours later when it expired
    /// with nothing able to renew it.
    struct LoginResponse: Decodable, Sendable {
        let token: String
        let refreshToken: String?
        /// True when `token` is the short-lived kind and needs refreshing.
        let isShortLived: Bool

        private enum RootKeys: String, CodingKey {
            case user
        }

        private enum UserKeys: String, CodingKey {
            case accessToken
            case refreshToken
            case token
        }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: RootKeys.self)
            let user = try root.nestedContainer(keyedBy: UserKeys.self, forKey: .user)

            let legacy = try user.decodeIfPresent(String.self, forKey: .token)
            let access = try user.decodeIfPresent(String.self, forKey: .accessToken)
            refreshToken = try user.decodeIfPresent(String.self, forKey: .refreshToken)

            if let legacy, !legacy.isEmpty {
                token = legacy
                isShortLived = false
            } else if let access {
                token = access
                isShortLived = true
            } else {
                throw DecodingError.keyNotFound(
                    UserKeys.accessToken,
                    .init(
                        codingPath: decoder.codingPath,
                        debugDescription: "Login response carried neither accessToken nor token."
                    )
                )
            }
        }

        var credential: ServerCredential {
            isShortLived || refreshToken != nil
                ? .audiobookshelfTokens(access: token, refresh: refreshToken)
                : .bearerToken(token)
        }
    }

    private func login(password: String) async throws -> LoginResponse {
        var request = URLRequest(url: try http.url(path: "login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "username": descriptor.username,
            "password": password
        ])
        // Ask for tokens in the body rather than only as cookies, so they can be
        // stored in the Keychain and survive a cookie jar being cleared.
        request.setValue("true", forHTTPHeaderField: "x-return-tokens")
        return try await http.decode(LoginResponse.self, from: request)
    }

    /// The renewal in flight, which every request that finds the access token
    /// expired waits for rather than starting its own.
    private var renewal: Task<Void, Error>?

    /// Cookies Audiobookshelf sets that hold a secret this app keeps in the
    /// Keychain instead. `/auth/refresh` sets `refresh_token` whatever the
    /// request asked for (`rotateTokensForSession`), and this client's
    /// session keeps cookies in memory for its life, so without this the
    /// thirty-day refresh token rode along on every request to the server.
    static let secretCookies: Set<String> = ["refresh_token"]

    /// Renews the access token once, however many requests found it expired.
    ///
    /// **Audiobookshelf rotates the refresh token at every renewal**, and up to
    /// 2.31 refused the previous one outright (from 2026-01 it allows ten
    /// seconds, then ten minutes, `REFRESH_TOKEN_GRACE_PERIOD`). This is an
    /// actor, and every `await` lets the next request in: Home asks for its
    /// shelves together, so the expired token came back refused several times
    /// at once and each refusal started a renewal with the same refresh
    /// token. The first rotated it; the rest were refused, and their screens
    /// said "sign-in expired" while the first had just succeeded. And the
    /// endpoint is behind Audiobookshelf's sign-in rate limit. Now the first
    /// caller renews and the others wait for it, so there is never more than
    /// one renewal, and never an older one finishing after a newer one.
    ///
    /// - Parameter refused: the access token the failing request carried. If
    ///   it is no longer the current one, a renewal has already happened since
    ///   that request went out, and the caller only needs to try again.
    private func renewAccessToken(refusing refused: String?) async throws {
        if let refused, refused != currentToken { return }
        if let renewal {
            return try await renewal.value
        }
        let task = Task { try await self.refreshAccessToken() }
        renewal = task
        defer { renewal = nil }
        try await task.value
    }

    /// Exchanges the refresh token for a new access token. Only ever called
    /// by `renewAccessToken(refusing:)`.
    ///
    /// Throws `credentialsRejected` when there is nothing to refresh with, which
    /// is what tells the setup screen to ask for the password again.
    private func refreshAccessToken() async throws {
        guard let refresh = credential.refreshToken else {
            throw ServerError.credentialsRejected
        }

        var request = URLRequest(url: try http.url(path: "auth/refresh"))
        request.httpMethod = "POST"
        // **This header only.** It was sent as `Authorization: Bearer` as
        // well, and Audiobookshelf reads the refresh token from the
        // `refresh_token` cookie or this header and nothing else, in every
        // version since 2.26 (`Auth.js`, `/auth/refresh`). A second copy of a
        // thirty-day secret is one more place for it to be logged.
        request.setValue(refresh, forHTTPHeaderField: "x-refresh-token")

        let response = try await http.decode(LoginResponse.self, from: request)
        await http.forgetCookies(named: Self.secretCookies)
        // A refresh response may omit the refresh token; keep the existing one.
        let renewed = ServerCredential.audiobookshelfTokens(
            access: response.token,
            refresh: response.refreshToken ?? refresh
        )
        credential = renewed
        credentialUpdated(renewed)

        ServerLog.connection.info("Refreshed Audiobookshelf access token")
    }

    private func verify(token: String) async throws {
        _ = try await http.data(for: authorised(URLRequest(url: try http.url(path: "api/me")), token: token))
    }

    private func authorised(_ request: URLRequest, token: String? = nil) throws -> URLRequest {
        var request = request
        guard let bearer = token ?? currentToken else {
            throw ServerError.notAuthenticated
        }
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return request
    }

    private var currentToken: String? { credential.accessToken }

    /// Runs a request, renewing an expired access token once and retrying.
    ///
    /// Every call goes through here so a token expiring mid-session shows up as
    /// a brief pause rather than an empty library.
    private func perform<T: Decodable & Sendable>(
        _ type: T.Type,
        _ build: () throws -> URLRequest
    ) async throws -> T {
        let token = currentToken
        do {
            return try await http.decode(type, from: try authorised(build(), token: token))
        } catch let error as ServerError where error.isAuthenticationFailure {
            try await renewAccessToken(refusing: token)
            return try await http.decode(type, from: try authorised(build()))
        }
    }

    /// `perform` for a request whose answer is not read.
    ///
    /// The progress push and both bookmark writes sent their requests straight
    /// through `http.data`, so they were three more places that did not renew
    /// an expired access token. The push is the one that mattered: on a server
    /// issuing only short-lived tokens the outbox stopped draining an hour
    /// after sign-in, and positions stayed on the phone.
    private func send(_ build: () throws -> URLRequest) async throws {
        let token = currentToken
        do {
            _ = try await http.data(for: try authorised(build(), token: token))
        } catch let error as ServerError where error.isAuthenticationFailure {
            try await renewAccessToken(refusing: token)
            _ = try await http.data(for: try authorised(build()))
        }
    }

    // MARK: - Libraries

    struct LibrariesResponse: Decodable, Sendable {
        struct Library: Decodable, Sendable {
            /// The half of a library's settings this app acts on.
            ///
            /// Everything else in there is server-side scanning and metadata
            /// configuration with no client meaning; both of these decide when
            /// something is finished, which is a thing the app must agree with
            /// the server about.
            struct Settings: Decodable, Sendable {
                let markAsFinishedTimeRemaining: TimeInterval?
                let markAsFinishedPercentComplete: Double?
            }
            let id: String
            let name: String
            /// `book` or `podcast`.
            let mediaType: String
            let settings: Settings?
        }
        let libraries: [Library]
    }

    func libraries() async throws -> [RemoteLibrary] {
        let response = try await perform(LibrariesResponse.self) {
            URLRequest(url: try http.url(path: "api/libraries"))
        }
        return response.libraries.compactMap { library in
            guard let kind = Self.kind(forMediaType: library.mediaType) else { return nil }
            return RemoteLibrary(
                id: library.id,
                name: library.name,
                kind: kind,
                itemCount: nil,
                finishRule: Self.finishRule(for: library.settings)
            )
        }
    }

    /// The library's *Mark media item as finished when* setting.
    ///
    /// A library predating the setting simply omits it, and so does a server
    /// too old to have it — both mean "whatever Audiobookshelf's own default
    /// is", which is what `audiobookshelfDefault` holds.
    static func finishRule(for settings: LibrariesResponse.Library.Settings?) -> FinishRule {
        FinishRule(
            timeRemaining: settings?.markAsFinishedTimeRemaining
                ?? FinishRule.audiobookshelfDefault.timeRemaining,
            percentComplete: settings?.markAsFinishedPercentComplete
        )
    }

    /// One rule per kind, from the libraries this account can see.
    ///
    /// **Deliberately not served from `librariesByKind`.** Its callers are the
    /// two moments the answer could have changed since it was last looked at —
    /// a server attaching, and a pull-to-refresh — and browse fills that cache
    /// on the first tab someone opens, so reusing it would have meant a forced
    /// refresh re-reading a value from minutes ago and reporting it as fresh.
    /// One `GET /api/libraries`, which the settings ride on already.
    func finishRules() async throws -> [MediaKind: FinishRule] {
        // `refreshLibraries` rather than a loop assigning into
        // `librariesByKind` — this runs on attach, so it is usually what
        // *primes* that cache, and priming it last-one-wins was the bug
        // `preferredLibraries` exists to fix.
        //
        // The rules are then read back off the chosen libraries rather than
        // off every library returned. "Finished" is a per-library setting, and
        // the only one that can be right is the one belonging to the library
        // this app actually browses — taking it from whichever library came
        // last would let an untouched E-Books library decide when an audiobook
        // counts as finished.
        try await refreshLibraries()
        return librariesByKind.compactMapValues(\.finishRule)
    }

    /// The rule to send with a push, without a request behind it.
    ///
    /// `pushProgress` runs on every flush — as often as every fifteen seconds
    /// while something plays — so this reads whatever browse or `finishRules`
    /// has already cached and fetches only on a cold adapter.
    private func cachedFinishRules() async -> [MediaKind: FinishRule] {
        if librariesByKind.isEmpty {
            _ = try? await finishRules()
        }
        return librariesByKind.compactMapValues(\.finishRule)
    }

    /// Picks the one library this app browses for each kind.
    ///
    /// **This app browses one library per kind, and choosing it by iteration
    /// order was a silent data-loss bug.** `librariesByKind[library.kind] =
    /// library` in a loop is last-one-wins, so on any account with more than
    /// one book library — which is ordinary in Audiobookshelf, where e-books
    /// and audiobooks are usually kept apart — whichever the server happened to
    /// list last became the whole of "Books". Measured against the public demo
    /// instance on 2026-08-29: it returns Audiobooks (16 items), E-Books (6),
    /// Mixed (0), Podcasts. The app took **Mixed**, so the Books tab was empty
    /// over a library holding sixteen audiobooks, with nothing anywhere saying
    /// why. That is the first thing anyone connecting that server sees.
    ///
    /// The rule: **the fullest library of its kind wins**, because an empty or
    /// nearly-empty library shadowing a full one is the failure this exists to
    /// prevent. A count the server would not give is not a claim of emptiness,
    /// so unknown counts sort *after* known ones but ahead of nothing, and ties
    /// — including "no counts at all", which is what an older server gives —
    /// fall back to the order the server listed them in, so the choice is at
    /// least stable across launches.
    ///
    /// - Parameter counts: item count per library id, for as many as could be
    ///   counted. Missing means unknown, never zero.
    static func preferredLibraries(
        from libraries: [RemoteLibrary],
        counts: [String: Int]
    ) -> [MediaKind: RemoteLibrary] {
        var byKind: [MediaKind: RemoteLibrary] = [:]
        for (index, library) in libraries.enumerated() {
            guard let incumbent = byKind[library.kind] else {
                byKind[library.kind] = library
                continue
            }
            let incumbentIndex = libraries.firstIndex { $0.id == incumbent.id } ?? 0
            if Self.beats(
                (library, counts[library.id], index),
                (incumbent, counts[incumbent.id], incumbentIndex)
            ) {
                byKind[library.kind] = library
            }
        }
        return byKind
    }

    /// Ordering for `preferredLibraries`: more items first, known before
    /// unknown, and the server's own order as the tie-break.
    private static func beats(
        _ candidate: (library: RemoteLibrary, count: Int?, index: Int),
        _ incumbent: (library: RemoteLibrary, count: Int?, index: Int)
    ) -> Bool {
        switch (candidate.count, incumbent.count) {
        case let (candidateCount?, incumbentCount?):
            if candidateCount != incumbentCount { return candidateCount > incumbentCount }
            return candidate.index < incumbent.index
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return candidate.index < incumbent.index
        }
    }

    /// How many items a library holds, or `nil` if the server would not say.
    ///
    /// `limit=1` rather than `limit=0`: the endpoint's `total` is what is
    /// wanted, and asking for a single row is the cheapest request that
    /// reliably carries one. Failure is not zero — it is unknown, and
    /// `preferredLibraries` treats the two very differently.
    private func itemCount(of library: RemoteLibrary) async -> Int? {
        guard let url = try? http.url(
            path: "api/libraries/\(library.id)/items",
            query: [
                URLQueryItem(name: "limit", value: "1"),
                URLQueryItem(name: "page", value: "0")
            ]
        ) else { return nil }
        let response = try? await perform(ABSLibraryItemsResponse.self) { URLRequest(url: url) }
        return response?.total
    }

    /// Fills `librariesByKind` deliberately rather than by iteration order.
    ///
    /// Costs one small request per library, once, on top of the
    /// `GET /api/libraries` that was already happening — two requests for the
    /// ordinary one-books-one-podcasts account. Everything afterwards reads the
    /// cache.
    ///
    /// **One request for everyone who asks at once.** Straight after
    /// connecting, Home's audiobook and podcast shelves and the finish-rule
    /// lookup all find `librariesByKind` empty together, and each fetched the
    /// list: three `GET /api/libraries` back to back in a device log
    /// (2026-09-26). Later callers now wait for the one in flight.
    @discardableResult
    private func refreshLibraries() async throws -> [RemoteLibrary] {
        if let librariesInFlight {
            return try await librariesInFlight.value
        }
        let task = Task { try await self.loadLibraries() }
        librariesInFlight = task
        defer { librariesInFlight = nil }
        return try await task.value
    }

    private var librariesInFlight: Task<[RemoteLibrary], Error>?

    private func loadLibraries() async throws -> [RemoteLibrary] {
        let all = try await libraries()
        // Only where there is actually a choice to make. An account with one
        // library of a kind pays nothing for this.
        let contested = Set(
            Dictionary(grouping: all, by: \.kind)
                .filter { $0.value.count > 1 }
                .flatMap { $0.value.map(\.id) }
        )
        var counts: [String: Int] = [:]
        for library in all where contested.contains(library.id) {
            if let count = await itemCount(of: library) { counts[library.id] = count }
        }
        librariesByKind = Self.preferredLibraries(from: all, counts: counts)
        return all
    }

    /// Unknown media types are dropped rather than guessed — a library we cannot
    /// classify is one we cannot browse correctly.
    static func kind(forMediaType mediaType: String) -> MediaKind? {
        switch mediaType.lowercased() {
        case "book": .audiobook
        case "podcast": .podcast
        default: nil
        }
    }

    // MARK: - Browse

    /// Cached so browse does not have to ask which library holds books each time.
    private var librariesByKind: [MediaKind: RemoteLibrary] = [:]

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        switch request.target {
        case let .libraryRoot(libraryID):
            return try await browseLibrary(id: libraryID, request: request)

        case let .recentlyAdded(kind), let .favourites(kind), let .recentlyPlayed(kind):
            guard let library = try await library(for: kind) else { return .empty }
            return try await browseLibrary(id: library.id, request: request)

        case let .inProgress(kind):
            // Previously this fell through to a plain library browse, which
            // quietly returned everything and called it "in progress".
            guard let library = try await library(for: kind) else { return .empty }
            return try await browseLibrary(
                id: library.id,
                request: request,
                filter: Self.filter(group: "progress", value: "in-progress")
            )

        case let .podcast(id):
            return try await browsePodcastEpisodes(itemID: id, request: request)

        case .authors:
            return try await browseAuthors(request)

        case let .author(id):
            guard let library = try await library(for: .audiobook) else { return .empty }
            return try await browseLibrary(
                id: library.id,
                request: request,
                filter: Self.filter(group: "authors", value: id)
            )

        case .series:
            return try await browseSeries(request)

        case let .seriesBooks(id):
            guard let library = try await library(for: .audiobook) else { return .empty }
            return try await browseSeriesBooks(libraryID: library.id, seriesID: id, request: request)

        case .latestEpisodes:
            return try await browseRecentEpisodes(request)

        case .artists, .artist, .album, .playlists, .playlist:
            throw ServerError.notSupported(capability: "Audiobookshelf has no artists, albums or playlists")
        }
    }

    /// Builds one of Audiobookshelf's `group.value` filters.
    ///
    /// The value half is base64, and the result is percent-escaped down to
    /// alphanumerics before it goes anywhere near a query string: base64
    /// produces `+`, `/` and `=`, and a `+` left as-is arrives at the server as
    /// a space.
    static func filter(group: String, value: String) -> String {
        let encoded = Data(value.utf8).base64EncodedString()
        let escaped = encoded.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? encoded
        return "\(group).\(escaped)"
    }

    private func library(for kind: MediaKind) async throws -> RemoteLibrary? {
        if let cached = librariesByKind[kind] { return cached }
        try await refreshLibraries()
        return librariesByKind[kind]
    }

    private func browseLibrary(
        id: String,
        request: BrowseRequest,
        filter: String? = nil,
        sort: String? = nil
    ) async throws -> BrowsePage {
        // ABS pages by page number rather than offset.
        let page = request.limit > 0 ? request.offset / request.limit : 0
        var query = [
            URLQueryItem(name: "limit", value: String(request.limit)),
            URLQueryItem(name: "page", value: String(page))
        ]
        // An explicit `sort:` argument is a caller that has its own ordering to
        // impose — a series listing, say. Otherwise the listener's choice wins,
        // and title is the fallback because it is what this always did.
        let resolved = sort ?? request.sort.audiobookshelfKeyPath ?? "media.metadata.title"
        query.append(URLQueryItem(name: "sort", value: resolved))
        if sort == nil, request.sort.isDescending {
            query.append(URLQueryItem(name: "desc", value: "1"))
        }
        let url = try http.url(
            path: "api/libraries/\(id)/items",
            query: query,
            // Already escaped by `filter(group:value:)`.
            percentEncodedQuery: filter.map { [URLQueryItem(name: "filter", value: $0)] } ?? []
        )
        let response = try await perform(ABSLibraryItemsResponse.self) {
            URLRequest(url: url)
        }

        let kind = librariesByKind.first { $0.value.id == id }?.key ?? .audiobook
        // E-books and items the server has marked missing are dropped rather
        // than listed — see `ABSLibraryItem.hasPlayableAudio(kind:)`.
        //
        // **Everything below counts in the server's rows, not in the rows that
        // survived.** `consumedCount` carries that distinction out to the
        // caller; paging on the filtered count would re-request the window it
        // just read. See `BrowsePage.consumedCount`.
        let items = response.results
        let entries = items
            .filter { $0.hasPlayableAudio(kind: kind) }
            .map { entry(for: $0, kind: kind) }
        if entries.count < items.count {
            ServerLog.library.info(
                "Skipped \(items.count - entries.count, privacy: .public) item(s) with no playable audio"
            )
        }

        return BrowsePage(
            entries: entries,
            offset: request.offset,
            totalCount: response.total,
            hasMore: response.hasMore(loadedSoFar: request.offset + items.count),
            consumedCount: items.count
        )
    }

    private func browseAuthors(_ request: BrowseRequest) async throws -> BrowsePage {
        guard let library = try await library(for: .audiobook) else { return .empty }
        let response = try await perform(ABSAuthorsResponse.self) {
            URLRequest(url: try http.url(path: "api/libraries/\(library.id)/authors"))
        }

        // Authors arrive in one unpaged response, so the ordering and the page
        // the caller asked for are both applied here.
        let entries = Self.authorEntries(from: response, serverID: descriptor.id)
        ServerLog.library.info(
            "Audiobookshelf returned \(entries.count, privacy: .public) authors"
        )
        return slice(entries, request: request)
    }

    private func browseSeries(_ request: BrowseRequest) async throws -> BrowsePage {
        guard let library = try await library(for: .audiobook) else { return .empty }
        let page = request.limit > 0 ? request.offset / request.limit : 0
        let response = try await perform(ABSSeriesResponse.self) {
            URLRequest(url: try http.url(
                path: "api/libraries/\(library.id)/series",
                query: [
                    URLQueryItem(name: "limit", value: String(request.limit)),
                    URLQueryItem(name: "page", value: String(page)),
                    URLQueryItem(name: "sort", value: "name")
                ]
            ))
        }

        let entries = Self.seriesEntries(from: response, serverID: descriptor.id)
        ServerLog.library.info(
            "Audiobookshelf returned \(entries.count, privacy: .public) series"
        )
        return BrowsePage(
            entries: entries,
            offset: request.offset,
            totalCount: response.total,
            hasMore: response.hasMore(loadedSoFar: request.offset + entries.count)
        )
    }

    /// The authors of a library, sorted by name. Pure, so what each row says
    /// and draws can be tested without a server.
    static func authorEntries(from response: ABSAuthorsResponse, serverID: UUID) -> [MediaEntry] {
        response.authors
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            .map { author in
                MediaEntry(
                    id: MediaID(serverID: serverID, kind: .audiobook, remoteID: author.id),
                    role: .author,
                    title: author.displayName,
                    subtitle: author.numBooks.map { Self.bookCount($0) },
                    // The server's own portrait when it has one; the circle
                    // placeholder otherwise (forensic audit V4).
                    artwork: author.imagePath == nil
                        ? .none
                        : .remote(authorImageID(serverID: serverID, authorID: author.id)),
                    childCount: author.numBooks
                )
            }
    }

    /// The series of a library, in the server's order. Pure, for the same
    /// reason as `authorEntries`.
    static func seriesEntries(from response: ABSSeriesResponse, serverID: UUID) -> [MediaEntry] {
        response.results.map { series in
            MediaEntry(
                id: MediaID(serverID: serverID, kind: .audiobook, remoteID: series.id),
                role: .series,
                title: series.displayName,
                subtitle: series.books.map { Self.bookCount($0.count) },
                artwork: seriesCover(series, serverID: serverID),
                childCount: series.books?.count
            )
        }
    }

    /// A series is drawn with the cover of its first book that has one, in the
    /// server's order, which is reading order: the book a listener would start
    /// with. The first book at all when none says it has a cover, since the
    /// server answers that with its own placeholder. Nothing when the response
    /// carried no books. This grid was a wall of letter tiles although every
    /// cover was already in the response (forensic audit V4).
    private static func seriesCover(_ series: ABSSeriesResponse.Series, serverID: UUID) -> ArtworkRef {
        guard let books = series.books,
              let book = books.first(where: { $0.media?.coverPath != nil }) ?? books.first
        else { return .none }
        return .remote(MediaID(serverID: serverID, kind: .audiobook, remoteID: book.id))
    }

    /// Marks a `.remote` reference as an author's image rather than an item's
    /// cover. Both live under the audiobook kind and the resolver decides the
    /// path from the reference alone.
    static let authorImageMarker = "author-image"

    static func authorImageID(serverID: UUID, authorID: String) -> MediaID {
        MediaID(serverID: serverID, kind: .audiobook, remoteID: authorID, subID: authorImageMarker)
    }

    static func isAuthorImage(_ id: MediaID) -> Bool {
        id.subID == authorImageMarker
    }

    /// Books within one series, in reading order where the server will give it.
    ///
    /// `sequence` is the sort the web client uses for a series, but it is not a
    /// sort key a library accepts in every other context, and a server that
    /// rejects it would otherwise turn a working screen into an error. Falling
    /// back to the default ordering costs only the reading order.
    private func browseSeriesBooks(
        libraryID: String,
        seriesID: String,
        request: BrowseRequest
    ) async throws -> BrowsePage {
        let filter = Self.filter(group: "series", value: seriesID)
        do {
            return try await browseLibrary(id: libraryID, request: request, filter: filter, sort: "sequence")
        } catch let error as ServerError {
            guard case .httpStatus = error else { throw error }
            ServerLog.library.error(
                "Series sequence sort rejected, retrying unsorted: \(LogSafe.describe(error), privacy: .public)"
            )
            return try await browseLibrary(id: libraryID, request: request, filter: filter, sort: nil)
        }
    }

    private func browseRecentEpisodes(_ request: BrowseRequest) async throws -> BrowsePage {
        guard let library = try await library(for: .podcast) else { return .empty }
        let page = request.limit > 0 ? request.offset / request.limit : 0
        let response = try await perform(ABSRecentEpisodesResponse.self) {
            URLRequest(url: try http.url(
                path: "api/libraries/\(library.id)/recent-episodes",
                query: [
                    URLQueryItem(name: "limit", value: String(request.limit)),
                    URLQueryItem(name: "page", value: String(page))
                ]
            ))
        }

        // An episode with no library item behind it cannot be identified, and
        // therefore cannot be played — dropping it beats a row that does
        // nothing when tapped.
        let entries = response.episodes.compactMap { episode -> MediaEntry? in
            guard let itemID = episode.libraryItemId else { return nil }
            let id = MediaID(serverID: descriptor.id, kind: .podcast, remoteID: itemID, subID: episode.id)
            return MediaEntry(
                id: id,
                role: .episode,
                title: episode.title ?? CoreStrings.text("Untitled episode"),
                subtitle: episode.showTitle,
                artwork: .remote(MediaID(serverID: descriptor.id, kind: .podcast, remoteID: itemID)),
                duration: episode.duration,
                publishedAt: episode.publishedDate
            )
        }
        ServerLog.library.info(
            "Audiobookshelf returned \(entries.count, privacy: .public) recent episodes of \(response.episodes.count, privacy: .public)"
        )
        return BrowsePage(
            entries: entries,
            offset: request.offset,
            totalCount: response.total,
            hasMore: response.hasMore(
                loadedSoFar: request.offset + response.episodes.count,
                pageSize: request.limit
            ),
            // What the server sent, not what survived the filter above, so a
            // caller's next offset lands on the next page rather than inside
            // this one.
            consumedCount: response.episodes.count
        )
    }

    private static func bookCount(_ count: Int) -> String {
        CoreStrings.text("\(count) books")
    }

    /// Applies a page to results an endpoint returned whole.
    private func slice(_ entries: [MediaEntry], request: BrowseRequest) -> BrowsePage {
        guard request.offset < entries.count else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: entries.count, hasMore: false)
        }
        let end = min(entries.count, request.offset + request.limit)
        return BrowsePage(
            entries: Array(entries[request.offset..<end]),
            offset: request.offset,
            totalCount: entries.count,
            hasMore: end < entries.count
        )
    }

    private func browsePodcastEpisodes(itemID: String, request: BrowseRequest) async throws -> BrowsePage {
        let item = try await libraryItem(id: itemID)
        let entries = Self.episodeEntries(of: item, itemID: itemID, serverID: descriptor.id)
        return BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false)
    }

    /// One `MediaEntry` per episode of a show, newest first.
    ///
    /// Pure and separable from the fetch for the same reason `resolvedTitle`
    /// is: the decision worth pinning down with a test is what each entry
    /// *says*, and that needs no network.
    ///
    /// **`subtitle` is the show's name, and must stay a name.** It used to be
    /// `episode.publishedDescription` — "2 hr ago", a string rendered against
    /// the clock at the moment of the fetch and then stored. A `MediaEntry`
    /// outlives that moment by a long way: `LibraryCache` keeps it, a download
    /// copies it onto the manifest (`DownloadManager.download`), and
    /// `DownloadGrouping` titles a whole show's group from its newest
    /// manifest's subtitle — so an episode downloaded two hours after it was
    /// published was still saying "2 hr ago" days later, and named its group
    /// that on the Downloads tab. `publishedAt` carries the *date*; the views
    /// format it at the moment they draw it (`Date.relativeDescription`).
    ///
    /// Newest first: a podcast is a feed, and the episode you want is almost
    /// always the most recent one. ABS returns them in ingest order.
    static func episodeEntries(
        of item: ABSLibraryItem,
        itemID: String,
        serverID: UUID
    ) -> [MediaEntry] {
        let showArtwork = MediaID(serverID: serverID, kind: .podcast, remoteID: itemID)
        return (item.media?.episodes ?? [])
            .sorted { ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0) }
            .map { episode in
                MediaEntry(
                    id: MediaID(
                        serverID: serverID,
                        kind: .podcast,
                        remoteID: itemID,
                        subID: episode.id
                    ),
                    role: .episode,
                    title: episode.title ?? CoreStrings.text("Untitled episode"),
                    subtitle: item.title,
                    artwork: .remote(showArtwork),
                    duration: episode.duration,
                    publishedAt: episode.publishedDate
                )
            }
    }

    /// Chapter marks from the item itself, not from a play session.
    ///
    /// `?expanded=1` carries `media.chapters` for a book, which is the same list
    /// the session returns — so a screen that lists chapters costs one GET and
    /// leaves no session behind on the server.
    ///
    /// **An episode is read from the show's own `media.episodes`, not skipped.**
    /// This used to `return []` for any id carrying a `subID`, on the reading
    /// that chapters belong to books — which is true of the *library item* and
    /// not of the file. An episode whose publisher shipped marks has them, and
    /// the only place this app could previously see them was the play session
    /// `playbackItem` opens. That made "list the chapters" and "open a session"
    /// the same request for podcasts, which is exactly the coupling this method
    /// exists to break: `PlaybackController.enrichChapters` fetching them for a
    /// *downloaded* episode is what put two zero-second sessions into a
    /// listener's Audiobookshelf history for audio that never touched the
    /// server.
    func chapters(for id: MediaID) async throws -> [Chapter] {
        let item = try await libraryItem(id: id.remoteID)
        let marks = if let episodeID = id.subID {
            item.media?.episodes?.first { $0.id == episodeID }?.chapters
        } else {
            item.media?.chapters
        }
        let chapters = (marks ?? []).domainChapters
        ServerLog.library.info(
            "Audiobookshelf returned \(chapters.count, privacy: .public) chapter(s)"
        )
        return chapters
    }

    private func libraryItem(id: String) async throws -> ABSLibraryItem {
        let url = try http.url(path: "api/items/\(id)", query: [
            URLQueryItem(name: "expanded", value: "1")
        ])
        return try await perform(ABSLibraryItem.self) { URLRequest(url: url) }
    }

    func entry(for id: MediaID) async throws -> MediaEntry {
        let item = try await libraryItem(id: id.remoteID)
        let showEntry = entry(for: item, kind: id.kind)

        // A book is the library item itself.
        guard let episodeID = id.subID else { return showEntry }

        // A podcast episode borrows the show's artwork but needs its own title,
        // and above all its own id: returning the show's would hand back
        // something that cannot be played, under the episode's name, and
        // "Continue listening" would offer a row that does nothing.
        let episode = item.media?.episodes?.first { $0.id == episodeID }
        if episode == nil {
            ServerLog.library.error(
                "Episode not present on its item; describing it from the show instead"
            )
        }
        return MediaEntry(
            id: id,
            role: .episode,
            title: episode?.title ?? showEntry.title,
            subtitle: item.title,
            artwork: showEntry.artwork,
            duration: episode?.duration,
            publishedAt: episode?.publishedDate
        )
    }

    private func entry(for item: ABSLibraryItem, kind: MediaKind) -> MediaEntry {
        let id = MediaID(serverID: descriptor.id, kind: kind, remoteID: item.id)
        return MediaEntry(
            id: id,
            role: kind == .podcast ? .podcast : .book,
            title: item.title,
            subtitle: item.subtitle,
            artwork: .remote(id),
            duration: item.duration,
            childCount: kind == .podcast ? item.media?.episodes?.count : item.media?.numTracks
        )
    }

    // MARK: - Search

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        // Navidrome owns music, so a music-scoped search has no answer here.
        if case let .kind(kind) = scope, kind == .music { return .empty }

        // Through the cached lookup every browse uses. This listed the
        // libraries itself, a `GET /api/libraries` per kind per keystroke
        // (developer's log, 2026-09-27).
        let kinds: [MediaKind] = if case let .kind(kind) = scope { [kind] } else { [.audiobook, .podcast] }
        var libraries: [RemoteLibrary] = []
        for kind in kinds {
            if let library = try await library(for: kind) { libraries.append(library) }
        }

        var entries: [MediaEntry] = []
        for library in libraries {

            let url = try http.url(
                path: "api/libraries/\(library.id)/search",
                query: [
                    URLQueryItem(name: "q", value: trimmed),
                    URLQueryItem(name: "limit", value: "25")
                ]
            )
            guard let response = try? await perform(ABSSearchResponse.self, {
                URLRequest(url: url)
            }) else { continue }

            // Same filter as browse. Search has no paging to keep honest, so
            // there is no `consumedCount` to carry here.
            entries += response.libraryItems
                .filter { $0.hasPlayableAudio(kind: library.kind) }
                .map { entry(for: $0, kind: library.kind) }
        }
        return SearchResults(entries: entries)
    }

    // MARK: - Playback

    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        try await playbackItem(for: id, known: nil)
    }

    /// Resolves from an entry a browse already returned.
    ///
    /// Every entry-construction site in this file already sets `title` and
    /// `subtitle` correctly for the episode it represents — from whichever
    /// endpoint actually produced the entry. Trusting that instead of
    /// re-deriving it by fetching the item again and matching `id.subID`
    /// against `media.episodes` sidesteps a mismatch this app has no way to
    /// detect ahead of time: if the id namespace a browse endpoint uses for
    /// `subID` ever disagrees with the id namespace `media.episodes` keys its
    /// own entries by, `playbackTitle(episodeID:)` finds no match and falls
    /// back to the show's own title — reporting an episode, including one a
    /// download permanently records the title of, under its show's name
    /// rather than its own. Found from a download made and completed six
    /// days after `playbackTitle` itself had already shipped and been
    /// tested, on an id `subID` was genuinely present on — so the fault was
    /// downstream of that function, in trusting a second, independent
    /// lookup to agree with the one a browse had already done correctly.
    func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        var item = try await playbackItem(for: entry.id, known: (entry.title, entry.subtitle))
        // The play session does not carry it; the browse that produced the
        // entry did.
        item.publishedAt = entry.publishedAt
        return item
    }

    /// Opens a play session and turns it into a `PlaybackItem`.
    ///
    /// This is the case `Timeline` exists for. ABS hands back one audio track
    /// per file, each with its own `startOffset` into the book, and those map
    /// onto `Timeline.Part` directly — so a fifteen-file book presents as one
    /// continuous position space with no special handling above this line.
    ///
    /// - Parameter known: the title/subtitle a caller already resolved
    ///   correctly, from an entry a browse produced. `nil` only when nothing
    ///   but the bare id is available, which is when this still falls back to
    ///   asking the item itself.
    ///   - needsTitle: false on the download path, which reads nothing from
    ///     the result but each part's URL. Without a `known` title this method
    ///     fetched the whole item record to find one, `GET /api/items/{id}`,
    ///     4 MB for a 1,486-file book, after every session it opened for a
    ///     download (developer's log, 2026-09-27).
    private func playbackItem(
        for id: MediaID,
        known: (title: String, subtitle: String?)?,
        needsTitle: Bool = true
    ) async throws -> PlaybackItem {
        guard currentToken != nil else { throw ServerError.notAuthenticated }
        // The token about to be written into every file URL must outlive the
        // request that uses it. See `streamTokenHeadroom`.
        try await renewIfExpiring()

        // Episodes post to a different path from books.
        let path = if let episodeID = id.subID {
            "api/items/\(id.remoteID)/play/\(episodeID)"
        } else {
            "api/items/\(id.remoteID)/play"
        }

        let body = try Self.jsonBody([
            "deviceInfo": ["clientName": "QuietCast", "deviceId": descriptor.id.uuidString],
            // Direct play wherever possible: transcoding a book the device can
            // already decode wastes server CPU and loses the original quality.
            "supportedMimeTypes": [
                "audio/mpeg", "audio/mp4", "audio/aac", "audio/flac",
                "audio/ogg", "audio/x-m4a", "audio/x-m4b"
            ],
            "mediaPlayer": "AVPlayer",
            "forceDirectPlay": true
        ])

        // **Through `perform`, like every other request here.** This one called
        // `http.decode` directly and so was the only request that did not renew
        // an expired access token. On a server that issues only short-lived
        // tokens (ABS 2.26 and later, when the legacy token is withheld) that
        // made the one request every play *and every download* depends on fail
        // with "Sign-in expired" an hour after signing in, while browsing
        // carried on working.
        let session = try await perform(ABSPlaybackSession.self) {
            var request = URLRequest(url: try http.url(path: path))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            return request
        }
        // Read after the request, which may have renewed it: the stream URLs
        // must carry the token that just worked, not the one that expired.
        guard let token = currentToken else { throw ServerError.notAuthenticated }

        // Audio URLs carry the token in the query string: AVURLAsset has no
        // supported way to send an Authorization header.
        let timeline = session.timeline { [http] path in
            try? http.url(
                path: path.hasPrefix("/") ? String(path.dropFirst()) : path,
                query: [URLQueryItem(name: "token", value: token)]
            )
        }

        guard !timeline.isEmpty else {
            throw ServerError.unsupportedServer(
                detail: CoreStrings.text("That item has no playable audio tracks.")
            )
        }

        let item = known == nil && needsTitle ? try? await libraryItem(id: id.remoteID) : nil
        let (title, subtitle) = Self.resolvedTitle(known: known, fallback: item, episodeID: id.subID)

        var resolved = PlaybackItem(
            id: id,
            title: title,
            subtitle: subtitle,
            artwork: .url(try await artworkURL(for: id, size: 600)),
            duration: ServerSeconds.sanitised(session.duration),
            timeline: timeline,
            chapters: session.domainChapters
        )
        // The first author: the one the player's "Go to author" opens.
        if id.kind == .audiobook {
            resolved.makerID = session.authorIDs.first
        }
        // The session this device now listens in: Audiobookshelf keeps one
        // per device and closed the previous one as it opened this.
        if let sessionID = session.id {
            listeningSession = (sessionID, id, session.currentTime ?? 0, Date())
        }
        return resolved
    }

    /// Picks between a caller's already-correct title and this file's own
    /// id-only derivation.
    ///
    /// Pure and separable from `playbackItem` on purpose, the same way
    /// `ABSLibraryItem.playbackTitle` is: this is the one decision in that
    /// method worth pinning down with a test that does not need a network.
    /// `known` always wins when present — that is the entire fix. `fallback`
    /// only matters when there was no entry to ask, which is when `known` is
    /// `nil`.
    static func resolvedTitle(
        known: (title: String, subtitle: String?)?,
        fallback: ABSLibraryItem?,
        episodeID: String?
    ) -> (title: String, subtitle: String?) {
        if let known { return known }
        let resolved = fallback?.playbackTitle(episodeID: episodeID)
        return (resolved?.title ?? CoreStrings.text("Untitled"), resolved?.subtitle)
    }

    /// The files of items being downloaded, read from the item itself, so
    /// each part's request does not ask again (pre-submission hardening C2).
    ///
    /// **A download opens no play session.** It used to: every part's request
    /// went through `POST api/items/{id}/play`, which is a listening session on
    /// the server, and Audiobookshelf keeps one per device, so a download
    /// started while a book was playing closed the session that book was
    /// being listened to in. The expanded item carries the same track list
    /// (`media.tracks`, an episode's `audioTrack`), measured against
    /// audiobooks.dev, so that is what is read, once per item, and reused
    /// while the token its URLs carry is current, up to thirty minutes.
    private var downloadTimelines: [String: (timeline: Timeline, resolvedAt: Date, token: String?)] = [:]

    /// Items being read right now, so every part asking for the same item
    /// waits for the one request rather than making its own (the watchdog
    /// asks for parts back to back; forensic audit G14).
    private var resolvingDownloads: [String: Task<Timeline, Error>] = [:]

    /// How long a resolved item's file URLs are reused for, at most.
    static let sessionReuseWindow: TimeInterval = 30 * 60

    /// Beyond this the cache is trimmed: several books downloading at once is
    /// the only way to reach it.
    private static let maximumCachedTimelines = 16

    /// An item's files as download requests, reading the item only if the
    /// last answer is stale.
    private func downloadTimeline(for id: MediaID, now: Date = Date()) async throws -> Timeline {
        let key = id.description
        if let cached = downloadTimelines[key],
           cached.token == currentToken,
           !tokenExpires(within: Self.streamTokenHeadroom, now: now),
           now.timeIntervalSince(cached.resolvedAt) < Self.sessionReuseWindow {
            return cached.timeline
        }
        if let resolving = resolvingDownloads[key] {
            return try await resolving.value
        }
        let resolving = Task { try await self.resolveDownloadTimeline(for: id) }
        resolvingDownloads[key] = resolving
        defer { resolvingDownloads[key] = nil }
        let timeline = try await resolving.value

        remember(timeline, for: key, now: now)
        return timeline
    }

    /// Keeps an item's download files for the parts that follow.
    private func remember(_ timeline: Timeline, for key: String, now: Date = Date()) {
        downloadTimelines = downloadTimelines.filter {
            now.timeIntervalSince($0.value.resolvedAt) < Self.sessionReuseWindow
        }
        if downloadTimelines.count >= Self.maximumCachedTimelines,
           let oldest = downloadTimelines.min(by: { $0.value.resolvedAt < $1.value.resolvedAt })?.key {
            downloadTimelines.removeValue(forKey: oldest)
        }
        downloadTimelines[key] = (timeline, now, currentToken)
    }

    /// What a download is queued from, read from the item rather than from a
    /// play session (developer's log, 2026-10-10).
    ///
    /// C2 took the session out of every part's request and left it one step
    /// earlier: each Download tap on a book or an episode, and each episode
    /// the podcast sweep fetched, resolved through `playbackItem(for:)`, which
    /// is `POST api/items/{id}/play`. Audiobookshelf keeps one session per
    /// device, so downloading one book closed the session another was playing
    /// in, and `listeningSession` moved onto the download, whose listening
    /// nothing would ever report. The expanded item carries everything a
    /// manifest records: the tracks, their lengths and the chapters. The files
    /// are kept for the parts' requests, which then read nothing more.
    func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem {
        let id = entry.id
        try await renewIfExpiring()
        let item = try await libraryItem(id: id.remoteID)
        let timeline = try downloadFiles(of: item, for: id)
        remember(timeline, for: id.description)
        let marks = if let episodeID = id.subID {
            item.media?.episodes?.first { $0.id == episodeID }?.chapters
        } else {
            item.media?.chapters
        }
        var resolved = PlaybackItem(
            id: id,
            title: entry.title,
            subtitle: entry.subtitle,
            artwork: .url(try await artworkURL(for: id, size: 600)),
            duration: timeline.duration,
            timeline: timeline,
            chapters: (marks ?? []).domainChapters
        )
        resolved.publishedAt = entry.publishedAt
        return resolved
    }

    /// Reads the item and builds its timeline from its own track list. See
    /// `downloadFiles(of:for:)`.
    private func resolveDownloadTimeline(for id: MediaID) async throws -> Timeline {
        try await renewIfExpiring()
        return try downloadFiles(of: try await libraryItem(id: id.remoteID), for: id)
    }

    /// An item's files for `id`, each through `/download`: the route that
    /// honours the server's per-user download permission (the plain file
    /// route does not), answers ranges for a resumed transfer, and names the
    /// file.
    private func downloadFiles(of item: ABSLibraryItem, for id: MediaID) throws -> Timeline {
        guard let token = currentToken else { throw ServerError.notAuthenticated }
        let tracks: [ABSPlaybackSession.AudioTrack] = if let episodeID = id.subID {
            (item.media?.episodes?.first { $0.id == episodeID }?.audioTrack).map { [$0] } ?? []
        } else {
            item.media?.tracks ?? []
        }
        let timeline = ABSPlaybackSession.timeline(of: tracks) { [http] path in
            try? http.url(
                path: Self.downloadPath(for: path),
                query: [URLQueryItem(name: "token", value: token)]
            )
        }
        guard !timeline.isEmpty else {
            throw ServerError.unsupportedServer(
                detail: CoreStrings.text("That item has no playable audio tracks.")
            )
        }
        return timeline
    }

    /// `/api/items/{id}/file/{ino}` as its `/download` route, which is the
    /// same file; any other shape is used as it is.
    static func downloadPath(for contentPath: String) -> String {
        let trimmed = contentPath.hasPrefix("/") ? String(contentPath.dropFirst()) : contentPath
        let segments = trimmed.split(separator: "/")
        guard segments.count == 5, segments[0] == "api", segments[1] == "items", segments[3] == "file" else {
            return trimmed
        }
        return trimmed + "/download"
    }

    // MARK: - Listening sessions

    /// The play session this device is listening in, kept so the time spent
    /// listening reaches the server's statistics (pre-submission hardening C2).
    ///
    /// **Every play opened a session and nothing ever spoke to it again.**
    /// Audiobookshelf counts listening time only through a session's `sync`
    /// (and saves a session only once it has some), so a listener's stats and
    /// listening history never showed anything played in QuietCast. Progress
    /// for this item now goes through the session, carrying the time listened
    /// since the last report, and the session is closed when playback ends.
    private var listeningSession: (id: String, item: MediaID, position: TimeInterval, reportedAt: Date)?

    /// Listening time since the last report: how far the position moved,
    /// never more than the clock allows at the fastest speed, and nothing for
    /// a jump backwards. A seek forward counts as listening only as far as
    /// the time that passed could have covered.
    static func timeListened(
        from previous: TimeInterval,
        to position: TimeInterval,
        since reportedAt: Date,
        now: Date
    ) -> TimeInterval {
        let moved = position - previous
        let elapsed = max(0, now.timeIntervalSince(reportedAt))
        guard moved > 0, moved.isFinite else { return 0 }
        return min(moved, elapsed * PlaybackSpeed.range.upperBound)
    }

    /// Reports one position through the listening session, if it is the one
    /// this entry belongs to. Returns `false` when there is no such session or
    /// the server no longer has it, and the caller pushes the ordinary way.
    private func syncListening(_ entry: LocalProgress, now: Date = Date()) async throws -> Bool {
        guard let session = listeningSession, session.item == entry.id, !entry.isFinished else { return false }
        let listened = Self.timeListened(from: session.position, to: entry.position, since: session.reportedAt, now: now)
        // Moved on before the request, so two flushes overlapping across the
        // `await` cannot both report the same seconds.
        listeningSession = (session.id, session.item, entry.position, now)
        var body: [String: Any] = [
            "currentTime": ServerSeconds.clamped(entry.position),
            "timeListened": ServerSeconds.clamped(listened)
        ]
        if let duration = ServerSeconds.sanitised(entry.duration) { body["duration"] = duration }
        let data = try Self.jsonBody(body)
        do {
            try await send {
                var request = URLRequest(url: try http.url(path: "api/session/\(session.id)/sync"))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = data
                return request
            }
            return true
        } catch let error as ServerError {
            // Gone: the server restarted, closed it as stale, or another play
            // replaced it. The ordinary push still records the position.
            if case let .httpStatus(code, _) = error, code == 404 {
                if listeningSession?.id == session.id { listeningSession = nil }
                return false
            }
            throw error
        }
    }

    /// Closes the listening session for `id`, so the server saves it with
    /// the time listened and stops showing this device as playing.
    func endListening(for id: MediaID) async {
        guard let session = listeningSession, session.item == id else { return }
        listeningSession = nil
        try? await send {
            var request = URLRequest(url: try http.url(path: "api/session/\(session.id)/close"))
            request.httpMethod = "POST"
            return request
        }
    }

    // MARK: - Tokens that expire, in URLs that have to last

    /// How long a token written into a stream or download URL must still have
    /// to run.
    ///
    /// Audiobookshelf refuses an expired access token in a URL's `token=`
    /// exactly as it does in a header (`jwtAuthCheck`, read in its source), and
    /// a 2.26-or-later access token lasts an hour by default. QuietCast prefers
    /// the legacy token, which never expires, and every release to 2.37.1
    /// still issues one, so this only matters on a server that stops: then a
    /// token with minutes left would be signed into a URL the player or the
    /// download session uses long afterwards.
    static let streamTokenHeadroom: TimeInterval = 10 * 60

    /// When a token expires, if it says: an access token is a JWT carrying
    /// `exp`, and the legacy token carries none.
    static func expiry(ofToken token: String) -> Date? {
        let segments = token.split(separator: ".")
        guard segments.count == 3 else { return nil }
        var payload = segments[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expiry = (claims["exp"] as? NSNumber)?.doubleValue
        else { return nil }
        return Date(timeIntervalSince1970: expiry)
    }

    /// Whether the current token runs out within `headroom`. Never, for a
    /// token that does not expire.
    private func tokenExpires(within headroom: TimeInterval, now: Date = Date()) -> Bool {
        guard let token = currentToken, let expiry = Self.expiry(ofToken: token) else { return false }
        return expiry.timeIntervalSince(now) < headroom
    }

    /// Renews a token that is about to run out, before it is written into a
    /// URL that has to outlive it.
    private func renewIfExpiring() async throws {
        guard tokenExpires(within: Self.streamTokenHeadroom) else { return }
        try await renewAccessToken(refusing: currentToken)
    }

    /// Fresh file URLs for an item that is playing, when the token its URLs
    /// carry expires; `nil` while this server issues the legacy token, which
    /// does not. See `MediaServer.refreshedTimeline(for:)`.
    ///
    /// A new play session, titled from the item, so nothing is fetched to
    /// name it: the one thing that changes is the token in each URL.
    func refreshedTimeline(for item: PlaybackItem) async throws -> Timeline? {
        guard item.id.serverID == descriptor.id,
              let token = currentToken,
              Self.expiry(ofToken: token) != nil
        else { return nil }
        return try await playbackItem(for: item.id, known: (item.title, item.subtitle)).timeline
    }

    /// One part's file, read from the item rather than from a play session.
    /// See `downloadTimelines`. Only the download path asks for this.
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        let timeline = try await downloadTimeline(for: id)
        guard let source = timeline.part(at: part)?.source else {
            throw ServerError.notFound(id)
        }
        return URLRequest(url: source.url)
    }

    /// One part's file through its `/download` route, which the server checks
    /// against the listener's download permission. Audiobookshelf's
    /// item-level `/download` returns the whole item as an archive, useless
    /// for per-part progress; this is the per-file one.
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        try await streamRequest(for: id, part: part, quality: quality)
    }

    /// A cover, **unsigned**: no token in it. See
    /// `MediaServer.artworkURL(for:size:)`.
    ///
    /// The token used to go in the query, on the reasoning that image loaders
    /// cannot set headers. Every image in this app is fetched by
    /// `PinnedURLSession`, which can, so it goes as a header instead, added in
    /// `signedRequest(for:)` and only for the request being made. In the query
    /// it was in every place that kept a cover URL, and in the access log of
    /// every proxy in front of the server, for every cover drawn; and
    /// Audiobookshelf 2.37.1 serves covers to a request with no token at all
    /// (measured on audiobooks.dev, 2026-10-03), so it was being spread about
    /// for nothing. The header keeps covers working on a server that does ask.
    ///
    /// An author's portrait lives at its own path; the reference says which.
    func artworkURL(for id: MediaID, size: Int) async throws -> URL {
        let path = Self.isAuthorImage(id)
            ? "api/authors/\(id.remoteID)/image"
            : "api/items/\(id.remoteID)/cover"
        return try http.url(path: path, query: [URLQueryItem(name: "width", value: String(size))])
    }

    /// Signs a cover with this server's current access token, as a header.
    ///
    /// Any `token` already in the URL, which is what every cover URL an older
    /// build saved carries, is taken out rather than sent: it may be stale,
    /// and a header is the one place it is not written down by somebody else.
    func signedRequest(for url: URL) async -> URLRequest? {
        guard ServerOrigin.contains(url, base: descriptor.baseURL), let token = currentToken else { return nil }
        var request = URLRequest(url: CredentialRedaction.redacting(url))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: - Progress

    private struct MeResponse: Decodable, Sendable {
        let mediaProgress: [ABSMediaProgress]?
        /// Bookmarks live on the user, not the item, so this one request carries
        /// every bookmark in the library.
        let bookmarks: [ABSBookmark]?
    }

    private struct ABSBookmark: Decodable, Sendable {
        let libraryItemId: String?
        let title: String?
        let time: TimeInterval?
        let createdAt: Double?
    }

    /// Everything the server knows, from a single request.
    ///
    /// `GET /api/me` carries the whole progress list, so one round trip covers
    /// the entire library rather than one per item.
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] {
        let response = try await perform(MeResponse.self) {
            URLRequest(url: try http.url(path: "api/me"))
        }

        return (response.mediaProgress ?? []).compactMap { entry in
            guard let itemID = entry.libraryItemId else { return nil }
            if let since, entry.updatedAt <= since { return nil }

            // An episode ID means a podcast; its absence means a book.
            let kind: MediaKind = entry.episodeId == nil ? .audiobook : .podcast
            return RemoteProgress(
                id: MediaID(
                    serverID: descriptor.id,
                    kind: kind,
                    remoteID: itemID,
                    subID: entry.episodeId
                ),
                position: ServerSeconds.sanitised(entry.currentTime) ?? 0,
                duration: ServerSeconds.sanitised(entry.duration),
                isFinished: entry.isFinished ?? false,
                updatedAt: entry.updatedAt
            )
        }
    }

    func pushProgress(_ progress: [LocalProgress]) async throws {
        let mine = progress.filter { $0.id.serverID == descriptor.id }
        guard !mine.isEmpty else { return }

        // Read once for the whole batch rather than per entry, and tolerated
        // being empty: a server that will not answer `api/libraries` should not
        // stop a position reaching it.
        let rules = await cachedFinishRules()

        var firstTransientFailure: Error?
        for entry in mine {
            do {
                // Through the listening session when it is this item's, so the
                // time listened counts (C2); the ordinary push otherwise.
                if try await syncListening(entry) { continue }
                try await push(entry, rule: rules[entry.id.kind])
            } catch let error as ServerError where Self.isPermanentPushFailure(error) {
                // **One dead entry must not hold the outbox shut.** This loop
                // used to rethrow on the first failure, and `flush` marks a
                // batch pushed all-or-nothing — so a single episode the server
                // had since deleted meant nothing was ever cleared, and every
                // flush re-sent the entire queue for ever. Swallowing it lets
                // the entry leave the outbox, which is the honest outcome: there
                // is no longer anything on the server to tell.
                ServerLog.library.error(
                    "Dropping progress for \(entry.id.remoteID, privacy: .private): \(LogSafe.describe(error), privacy: .public)"
                )
            } catch {
                // Offline, or the server is briefly unwell. Keep going — the
                // rest of the batch may still land — and rethrow at the end so
                // the whole batch stays queued for the next attempt.
                firstTransientFailure = firstTransientFailure ?? error
            }
        }

        if let firstTransientFailure { throw firstTransientFailure }
    }

    /// Whether retrying this push could ever succeed.
    ///
    /// 404 is the one that actually happens: Audiobookshelf removes podcast
    /// episodes, and a position for an episode that is gone can never be
    /// delivered. 400 means the payload itself is wrong, which resending will
    /// not improve. Auth failures are explicitly *not* permanent — the token
    /// gets renewed and the next flush works.
    static func isPermanentPushFailure(_ error: ServerError) -> Bool {
        guard !error.isAuthenticationFailure else { return false }
        return switch error {
        case let .httpStatus(code, _): code == 400 || code == 404 || code == 410
        default: false
        }
    }

    private func push(_ entry: LocalProgress, rule: FinishRule?) async throws {
        // Episodes patch a different path from books.
        let path = if let episodeID = entry.id.subID {
            "api/me/progress/\(entry.id.remoteID)/\(episodeID)"
        } else {
            "api/me/progress/\(entry.id.remoteID)"
        }

        let body = try Self.jsonBody(Self.progressBody(for: entry, rule: rule))
        try await send {
            var request = URLRequest(url: try http.url(path: path))
            request.httpMethod = "PATCH"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            return request
        }
    }

    /// The `PATCH /api/me/progress/…` payload.
    ///
    /// Separated from the request so it can be asserted directly — there is no
    /// HTTP harness in this suite, and the two decisions below are both ones
    /// that failed silently in a way no compile and no round trip would show.
    /// A request body, refused here rather than by `JSONSerialization`,
    /// which raises an Objective-C exception for a value it cannot write,
    /// infinity above all, and Swift cannot catch one (HS2).
    static func jsonBody(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw ServerError.invalidURL("request body")
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    static func progressBody(for entry: LocalProgress, rule: FinishRule?) -> [String: Any] {
        var body: [String: Any] = ["isFinished": entry.isFinished]

        // **This endpoint applies the finish rule from the request, not from
        // the library.** Only Audiobookshelf's play-session endpoints fill
        // these in server-side (`PlaybackSessionManager.syncSession`), so
        // leaving them out made the server fall back to its built-in ten
        // seconds and disagree with the setting its own owner had chosen.
        // Sending them is what makes a listener's thirty-second threshold mean
        // thirty seconds on both sides.
        if let rule {
            body["markAsFinishedTimeRemaining"] = rule.timeRemaining
            if let percent = rule.percentComplete {
                body["markAsFinishedPercentComplete"] = percent
            }
        }

        // Only send a fraction when the duration is known; a wrong one would
        // make the server show a book as complete that is not.
        // Only finite numbers ever go in: `JSONSerialization` raises an
        // exception Swift cannot catch for an infinite one (HS2).
        let position = ServerSeconds.clamped(entry.position)
        if let duration = ServerSeconds.sanitised(entry.duration), duration > 0 {
            body["currentTime"] = position
            body["duration"] = duration
            body["progress"] = min(1, max(0, position / duration))
        } else if !entry.isFinished {
            body["currentTime"] = position
        }
        // Finished with no duration deliberately sends *no* `currentTime`, and
        // this is not a tidiness point. `setFinished` stores position zero when
        // it has no duration to store instead, and the server's own rule is
        // that an item whose `currentTime` changed but does not clear the
        // threshold gets `isFinished` set back to false — so a marked-played
        // episode arrived, was accepted, and was un-marked again inside the
        // same request. Omitting `currentTime` leaves it unchanged, which
        // leaves that branch (`this.changed('currentTime')`) unreached.

        return body
    }

    func setFavourite(_ id: MediaID, favourite: Bool) async throws {
        throw ServerError.notSupported(capability: "Audiobookshelf has no favourites")
    }

    // MARK: - Bookmarks

    /// Audiobookshelf keeps bookmarks on the *user*, not the item, so they all
    /// arrive together on `/api/me` and are filtered here.
    ///
    /// They are also keyed by `(libraryItemId, time)` with no id of their own,
    /// which is why `removeBookmark` takes a time. Times are whole seconds
    /// server-side; sending a fractional one silently matches nothing.
    ///
    /// **A podcast episode cannot have one.** The whole key is the library item,
    /// and for a podcast that is the *show* — so every episode of a show shares
    /// one bookmark list, and a mark saved forty minutes into episode five would
    /// appear in episode six and seek to a moment that means nothing there.
    /// Refusing is the honest answer; the alternative is a feature that silently
    /// mixes up which episode you were in.
    func bookmarks(for id: MediaID) async throws -> [Bookmark] {
        guard id.subID == nil else { return [] }

        let response = try await perform(MeResponse.self) {
            URLRequest(url: try http.url(path: "api/me"))
        }
        return (response.bookmarks ?? [])
            .filter { $0.libraryItemId == id.remoteID }
            .compactMap { bookmark in
                guard let time = ServerSeconds.sanitised(bookmark.time) else { return nil }
                return Bookmark(
                    itemID: id,
                    time: time,
                    title: bookmark.title ?? "Bookmark",
                    // ABS reports timestamps in milliseconds, as it does for
                    // `lastUpdate` on progress.
                    createdAt: bookmark.createdAt.map { Date(timeIntervalSince1970: $0 / 1_000) }
                )
            }
            .sorted { $0.time < $1.time }
    }

    func addBookmark(_ id: MediaID, at time: TimeInterval, title: String) async throws -> Bookmark {
        guard id.subID == nil else {
            throw ServerError.notSupported(
                capability: "Audiobookshelf bookmarks belong to a whole item, not one episode"
            )
        }

        let body = try Self.jsonBody([
            "time": Int(saturating: ServerSeconds.clamped(time).rounded()),
            "title": title
        ])
        try await send {
            var request = URLRequest(url: try http.url(path: "api/me/item/\(id.remoteID)/bookmark"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            return request
        }
        ServerLog.library.info("Added bookmark at \(Int(saturating: time), privacy: .public)s")
        return Bookmark(itemID: id, time: time.rounded(), title: title, createdAt: Date())
    }

    func removeBookmark(_ id: MediaID, at time: TimeInterval) async throws {
        try await send {
            var request = URLRequest(
                url: try http.url(path: "api/me/item/\(id.remoteID)/bookmark/\(Int(saturating: ServerSeconds.clamped(time).rounded()))")
            )
            request.httpMethod = "DELETE"
            return request
        }
    }
}
