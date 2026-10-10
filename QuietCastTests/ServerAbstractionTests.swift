import Foundation
import Testing
@testable import QuietCastCore

@Suite("Subsonic authentication")
struct SubsonicAuthTests {

    @Test("Derives the token the protocol specifies")
    func tokenDerivation() {
        // The worked example from the Subsonic API documentation:
        // password "sesame", salt "c19b2d" → md5 26719a1196d2a940705a59634eb18eab
        #expect(SubsonicAuth.token(password: "sesame", salt: "c19b2d") == "26719a1196d2a940705a59634eb18eab")
    }

    @Test("Salted-token mode sends username, token and salt but never the password")
    func saltedTokenQuery() {
        let items = SubsonicAuth.queryItems(
            for: .saltedToken(username: "jacob", password: "sesame"),
            salt: "c19b2d"
        )
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value) })

        #expect(byName["u"] == "jacob")
        #expect(byName["t"] == "26719a1196d2a940705a59634eb18eab")
        #expect(byName["s"] == "c19b2d")
        #expect(byName["f"] == "json")
        #expect(byName["c"] == "QuietCast")
        #expect(byName["v"] == SubsonicAuth.protocolVersion)

        // The password itself must never appear in a URL.
        #expect(!items.contains { $0.value == "sesame" })
        #expect(byName["p"] == nil)
    }

    @Test("API-key mode sends no username or token")
    func apiKeyQuery() {
        let items = SubsonicAuth.queryItems(for: .apiKey("abc123"))
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value) })

        #expect(byName["apiKey"] == "abc123")
        #expect(byName["u"] == nil)
        #expect(byName["t"] == nil)
        #expect(byName["s"] == nil)
    }

    @Test("Each request gets a fresh salt, so a captured token cannot be replayed")
    func saltIsRandomPerRequest() {
        let salts = Set((0..<50).map { _ in SubsonicAuth.randomSalt() })
        #expect(salts.count > 45)
        #expect(SubsonicAuth.randomSalt().count >= 6)
    }

    @Test("Decodes a successful response envelope")
    func decodesOKEnvelope() throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome",\
        "serverVersion":"0.53.3","openSubsonic":true}}
        """
        let envelope = try JSONDecoder().decode(SubsonicEnvelope.self, from: Data(json.utf8))

        #expect(envelope.isOK)
        #expect(envelope.type == "navidrome")
        #expect(envelope.openSubsonic == true)
        try envelope.check()
    }

    @Test("A rejected password surfaces as an authentication failure, not a generic error")
    func decodesAuthFailure() throws {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1",\
        "error":{"code":40,"message":"Wrong username or password"}}}
        """
        let envelope = try JSONDecoder().decode(SubsonicEnvelope.self, from: Data(json.utf8))

        #expect(!envelope.isOK)
        #expect(envelope.error?.isAuthenticationFailure == true)
        #expect(envelope.error?.serverError == .credentialsRejected)

        #expect(throws: ServerError.credentialsRejected) {
            try envelope.check()
        }
    }

    @Test("A non-auth error keeps its own code and message")
    func decodesRemoteError() throws {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1",\
        "error":{"code":70,"message":"The requested data was not found"}}}
        """
        let envelope = try JSONDecoder().decode(SubsonicEnvelope.self, from: Data(json.utf8))

        #expect(envelope.error?.isAuthenticationFailure == false)
        #expect(envelope.error?.serverError == .remote(code: 70, message: "The requested data was not found"))
    }

    @Test("Reads the advertised OpenSubsonic extensions")
    func decodesExtensions() throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonicExtensions":[\
        {"name":"apiKeyAuthentication","versions":[1]},{"name":"songLyrics","versions":[1]}]}}
        """
        let response = try JSONDecoder().decode(SubsonicExtensionsResponse.self, from: Data(json.utf8))
        #expect(response.names == ["apiKeyAuthentication", "songLyrics"])
    }

    @Test("A server with no extensions decodes to an empty set, not a failure")
    func decodesMissingExtensions() throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        let response = try JSONDecoder().decode(SubsonicExtensionsResponse.self, from: Data(json.utf8))
        #expect(response.names.isEmpty)
    }
}

@Suite("Server capabilities")
struct ServerCapabilitiesTests {

    @Test("Navidrome does not sync resume position; Audiobookshelf does")
    func resumePositionAsymmetry() {
        #expect(!ServerCapabilities.navidrome().syncsResumePosition)
        #expect(ServerCapabilities.audiobookshelf().syncsResumePosition)
    }

    @Test("Music resume stays local even on a server that could sync it")
    func musicResumeIsAlwaysLocal() {
        // Nobody resumes a three-minute song, so this is by design, not omission.
        #expect(!ServerCapabilities.audiobookshelf().resumePositionIsShared(for: .music))
        #expect(ServerCapabilities.audiobookshelf().resumePositionIsShared(for: .audiobook))
        #expect(ServerCapabilities.audiobookshelf().resumePositionIsShared(for: .podcast))
    }

    @Test("Navidrome shares no resume position for any kind")
    func navidromeSharesNothing() {
        let capabilities = ServerCapabilities.navidrome()
        for kind in MediaKind.allCases {
            #expect(!capabilities.resumePositionIsShared(for: kind))
        }
    }

    @Test("Each server kind owns the media it is the source of truth for")
    func providedKinds() {
        #expect(ServerKind.navidrome.providedKinds == [.music])
        #expect(ServerKind.audiobookshelf.providedKinds == [.audiobook, .podcast])

        // Every kind has exactly one owner — no ambiguity about who to ask.
        for kind in MediaKind.allCases {
            let owners = ServerKind.allCases.filter { $0.providedKinds.contains(kind) }
            #expect(owners.count == 1, "\(kind) should have exactly one owning server")
        }
    }

    @Test("Whether a kind syncs is answerable without a connection")
    func syncsWithoutConnection() {
        // Offline listening must still queue its position. Deciding this from a
        // live server meant a plane journey recorded locally and never sent.
        #expect(ServerCapabilities.syncsResumePosition(for: .audiobook))
        #expect(ServerCapabilities.syncsResumePosition(for: .podcast))
        #expect(!ServerCapabilities.syncsResumePosition(for: .music))
    }

    @Test("Extensions carry through to capabilities")
    func extensionsPropagate() {
        let capabilities = ServerCapabilities.navidrome(extensions: ["apiKeyAuthentication"])
        #expect(capabilities.extensions.contains("apiKeyAuthentication"))
    }

    @Test("Only Navidrome can create or edit playlists")
    func playlistEditingIsNavidromeOnly() {
        #expect(ServerCapabilities.navidrome().supportsPlaylistEditing)
        #expect(!ServerCapabilities.audiobookshelf().supportsPlaylistEditing)
    }
}

@Suite("Server errors")
struct ServerErrorTests {

    @Test("Authentication failures are recognised however they arrive")
    func authenticationFailureDetection() {
        #expect(ServerError.credentialsRejected.isAuthenticationFailure)
        #expect(ServerError.notAuthenticated.isAuthenticationFailure)
        #expect(ServerError.httpStatus(code: 401, detail: nil).isAuthenticationFailure)
        #expect(ServerError.httpStatus(code: 403, detail: nil).isAuthenticationFailure)

        #expect(!ServerError.httpStatus(code: 500, detail: nil).isAuthenticationFailure)
        #expect(!ServerError.network(detail: "offline").isAuthenticationFailure)
        #expect(!ServerError.untrustedCertificate(host: "music.local").isAuthenticationFailure)
    }
}

@Suite("Credential storage")
struct CredentialStoreTests {

    @Test("Stores and retrieves a credential per server")
    func storesPerServer() throws {
        let store = InMemoryCredentialStore()
        let first = UUID()
        let second = UUID()

        try store.save(.password("one"), for: first)
        try store.save(.bearerToken("two"), for: second)

        #expect(try store.credential(for: first) == .password("one"))
        #expect(try store.credential(for: second) == .bearerToken("two"))
        #expect(try store.credential(for: UUID()) == nil)
    }

    @Test("Deleting one server leaves the other alone")
    func deletesIndependently() throws {
        let store = InMemoryCredentialStore()
        let first = UUID()
        let second = UUID()
        try store.save(.password("one"), for: first)
        try store.save(.password("two"), for: second)

        try store.delete(for: first)

        #expect(try store.credential(for: first) == nil)
        #expect(try store.credential(for: second) == .password("two"))
    }

    @Test("The redacted description never contains the secret, nor its length")
    func redactionHidesSecrets() {
        let secret = "hunter2-correct-horse"
        for credential in [
            ServerCredential.password(secret),
            .apiKey(secret),
            .bearerToken(secret),
            .audiobookshelfTokens(access: secret, refresh: secret)
        ] {
            #expect(!credential.redactedDescription.contains(secret))
            // `ServerStore.commit` logs this as `.public`, and a secret's length
            // is the one thing a guesser otherwise has to search over.
            #expect(!credential.redactedDescription.contains("\(secret.count)"))
        }
    }
}

@Suite("Media entry navigation")
struct MediaEntryNavigationTests {

    private let server = UUID()

    private func entry(_ role: MediaEntry.Role, kind: MediaKind) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: "1"),
            role: role,
            title: "Thing"
        )
    }

    @Test("Books and episodes are played; containers are opened")
    func playableRoles() {
        // Getting this wrong is what produced "book has no children": the grid
        // navigated into a book, and a book has nothing inside it.
        #expect(entry(.book, kind: .audiobook).isPlayable)
        #expect(entry(.episode, kind: .podcast).isPlayable)
        #expect(entry(.track, kind: .music).isPlayable)

        #expect(!entry(.podcast, kind: .podcast).isPlayable)
        #expect(!entry(.album, kind: .music).isPlayable)
        #expect(!entry(.artist, kind: .music).isPlayable)
        #expect(!entry(.playlist, kind: .music).isPlayable)
    }

    @Test("Every role is either playable or has somewhere to navigate")
    func rolesAreExhaustive() {
        // A role that is neither leaves the user tapping something inert.
        let containers: Set<MediaEntry.Role> = [.artist, .album, .playlist, .podcast]
        for role in [MediaEntry.Role.artist, .album, .track, .playlist, .book, .podcast, .episode] {
            let sample = entry(role, kind: .music)
            #expect(
                sample.isPlayable != containers.contains(role),
                "\(role.rawValue) is neither playable nor a container"
            )
        }
    }

    @Test("An episode's show entry reuses its own remote id, artwork and subtitle")
    func episodeDerivesItsShow() throws {
        // An episode's MediaID.remoteID already *is* the show's item id
        // (subID is the episode) and its artwork already points at the
        // show's own cover — this must not need a server round trip to build.
        let episode = MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show_1", subID: "ep_9"),
            role: .episode,
            title: "Low Tide",
            subtitle: "Field Notes",
            artwork: .url(URL(string: "https://example.test/cover.jpg")!)
        )

        let show = try #require(episode.podcastShowEntry)
        #expect(show.role == .podcast)
        #expect(show.id == MediaID(serverID: server, kind: .podcast, remoteID: "show_1"))
        #expect(show.id.subID == nil)
        #expect(show.title == "Field Notes")
        #expect(show.artwork == episode.artwork)
    }

    @Test("A podcast episode with no subtitle falls back to its own title for the show")
    func episodeWithNoSubtitleFallsBack() {
        let episode = MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show_2", subID: "ep_1"),
            role: .episode,
            title: "Untitled episode"
        )
        #expect(episode.podcastShowEntry?.title == "Untitled episode")
    }

    @Test("Only an episode derives a show entry")
    func nonEpisodesHaveNoShowEntry() {
        #expect(entry(.book, kind: .audiobook).podcastShowEntry == nil)
        #expect(entry(.track, kind: .music).podcastShowEntry == nil)
        #expect(entry(.podcast, kind: .podcast).podcastShowEntry == nil)
    }
}

@Suite("Audiobookshelf library mapping")
struct AudiobookshelfMappingTests {

    @Test("Maps the media types Audiobookshelf reports")
    func mapsKnownTypes() {
        #expect(MediaKind(rawValue: "audiobook") == .audiobook)
        #expect(MediaKind(rawValue: "podcast") == .podcast)
        #expect(MediaKind(rawValue: "music") == .music)
    }
}
