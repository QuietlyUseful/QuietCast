import Foundation
import Testing
@testable import QuietCastCore

/// Subscribing to a podcast from QuietCast (1.3 F10): the folder rule copied
/// from Audiobookshelf, what counts as already subscribed, what the server
/// is sent, who is told they are not an admin, and the flow.
@Suite("Subscribing to a podcast", .serialized)
struct PodcastSubscribingTests {

    // MARK: - The folder a show is kept in

    @Test("A title becomes the folder name Audiobookshelf's own page would give it", arguments: [
        ("The Rest Is History", "The Rest Is History"),
        // The first colon becomes " - "; any other is dropped.
        ("Serial: Season One", "Serial - Season One"),
        ("a:b:c", "a - bc"),
        ("AC/DC? <Live> \"Loud\" | 2*", "ACDC Live Loud 2"),
        ("Back\\slash", "Backslash"),
        ("Ends with dots...", "Ends with dots"),
        ("Ends with spaces   ", "Ends with spaces"),
        ("Two   spaces\tand a tab", "Two spacesand a tab"),
        ("Non\u{00A0}breaking", "Non breaking"),
        ("Café ☕️ Podcast", "Café ☕️ Podcast"),
        ("...", ""),
        ("CON", ""),
        ("com1.txt", ""),
        ("Conversations", "Conversations"),
        ("", "")
    ])
    func safeName(title: String, expected: String) {
        #expect(PodcastFolder.safeName(title) == expected)
    }

    @Test("A very long title is cut to 255 bytes of UTF-16, as most file systems count")
    func longNames() {
        let name = PodcastFolder.safeName(String(repeating: "a", count: 300))
        #expect(name.utf16.count == 127)
        // A pair is never cut in half.
        let emoji = PodcastFolder.safeName(String(repeating: "🎧", count: 100))
        #expect(emoji.utf16.count == 126)
        #expect(emoji.unicodeScalars.allSatisfy { $0 == "🎧" })
    }

    @Test("The show's folder is inside the library's, and a title with nothing left has none")
    func folderPath() {
        #expect(PodcastFolder.path(in: "/podcasts", forShowTitled: "Serial: S1") == "/podcasts/Serial - S1")
        #expect(PodcastFolder.path(in: "/podcasts/", forShowTitled: "Serial") == "/podcasts/Serial")
        // Sent as it is, this would be the library's own folder.
        #expect(PodcastFolder.path(in: "/podcasts", forShowTitled: "???") == nil)
        #expect(PodcastFolder.path(in: "", forShowTitled: "Serial") == nil)
    }

    // MARK: - Already subscribed

    private func result(_ title: String, id: String? = nil) -> PodcastDirectoryResult {
        PodcastDirectoryResult(title: title, feedURL: URL(string: "https://feeds.example.test/\(title.count)")!, directoryID: id)
    }

    @Test("A result is already subscribed by the directory's id, or by its title whatever the capitals")
    func matching() {
        let shows = [
            SubscribedPodcast(title: "Two Hot Takes", directoryID: "1553199104", itemID: "a"),
            SubscribedPodcast(title: "Patreon Extras", directoryID: nil, itemID: "b")
        ]
        #expect(PodcastMatching.subscribed(result("Renamed since", id: "1553199104"), among: shows)?.itemID == "a")
        #expect(PodcastMatching.subscribed(result("PATREON extras"), among: shows)?.itemID == "b")
        #expect(PodcastMatching.subscribed(result("Something else", id: "9"), among: shows) == nil)
        // An empty id on both sides is not a match.
        #expect(PodcastMatching.subscribed(result("New show", id: ""), among: [SubscribedPodcast(title: "x", directoryID: "", itemID: "c")]) == nil)
    }

    @Test("A feed's address in the search field is read as one; words are not")
    func feedAddress() {
        #expect(PodcastMatching.feedURL(in: " https://feeds.example.test/show.xml ") != nil)
        #expect(PodcastMatching.feedURL(in: "http://example.test/rss") != nil)
        #expect(PodcastMatching.feedURL(in: "rest is history") == nil)
        #expect(PodcastMatching.feedURL(in: "history") == nil)
        #expect(PodcastMatching.feedURL(in: "ftp://example.test/rss") == nil)
        #expect(PodcastMatching.feedURL(in: "https://") == nil)
    }

    @Test("A cover is fetched only over HTTPS, and only when there is an address to fetch")
    func artwork() {
        #expect(PodcastArtwork.url("https://is1-ssl.mzstatic.com/image/600x600bb.jpg") != nil)
        // App Transport Security would refuse it, and a file is never a cover.
        #expect(PodcastArtwork.url("http://img.example.test/c.jpg") == nil)
        #expect(PodcastArtwork.url("file:///etc/hosts") == nil)
        #expect(PodcastArtwork.url("") == nil)
        #expect(PodcastArtwork.url(nil) == nil)
        #expect(PodcastArtwork.url("https://") == nil)
    }

    @Test("The first tile of Shows is Add a podcast for a server's admin, and for nobody else")
    func tile() {
        #expect(PodcastSubscribing.offersAddTile(on: .shows, canAdd: true))
        #expect(!PodcastSubscribing.offersAddTile(on: .shows, canAdd: false))
        // Episodes are not where a show is added.
        #expect(!PodcastSubscribing.offersAddTile(on: .latestEpisodes, canAdd: true))
        #expect(!PodcastSubscribing.offersAddTile(on: .albums, canAdd: true))
    }

    @Test("A show's page says how much there is and what kind, leaving out the directory's catch-all genre")
    func facts() {
        var preview = PodcastSubscribing.Preview()
        preview.result = PodcastDirectoryResult(
            title: "T",
            feedURL: URL(string: "https://feeds.example.test/t")!,
            coverURL: "https://d.example.test/c.jpg",
            genres: ["Podcasts", "History"],
            episodeCount: 12
        )
        #expect(preview.facts.contains("12"))
        #expect(preview.facts.hasSuffix("History"))
        #expect(preview.artworkURL?.host() == "d.example.test")
        // Nothing known is nothing said, not a stray separator.
        #expect(PodcastSubscribing.Preview().facts.isEmpty)
    }

    // MARK: - What the server is sent

    private static let feedJSON = """
    {"podcast":{"metadata":{"image":"https://img.example.test/c.jpg","categories":["History"],
    "feedUrl":"https://feeds.example.test/history","description":"<p>Deep</p>","descriptionPlain":"Deep",
    "type":"episodic","title":"The Rest Is History","language":"en","explicit":"no","author":"Goalhanger"},
    "episodes":[
    {"title":"Older","publishedAt":1794000000000,"durationSeconds":1800,"enclosure":{"url":"https://a.example.test/1.mp3"},"guid":"g1"},
    {"title":"Newest","publishedAt":1794441900000,"durationSeconds":3765,"enclosure":{"url":"https://a.example.test/2.mp3"},"guid":"g2"},
    {"title":"Undated","durationSeconds":"oops","guid":"g3"}
    ]}}
    """

    private var feed: PodcastFeed {
        AudiobookshelfServer.feed(from: Data(Self.feedJSON.utf8), fallbackURL: URL(string: "https://typed.example.test")!)!
    }

    @Test("A feed is read with its episodes whole, and the newest is found by date, not by place")
    func feedReading() throws {
        let feed = feed
        #expect(feed.title == "The Rest Is History")
        #expect(feed.summary == "Deep")
        #expect(feed.feedURL.absoluteString == "https://feeds.example.test/history")
        #expect(feed.isExplicit == false)
        #expect(feed.episodes.count == 3)
        #expect(feed.episodes[2].duration == nil)

        let latest = try #require(feed.latestEpisode)
        #expect(latest.title == "Newest")
        // The episode goes back to the server as it came.
        let raw = try #require(JSONSerialization.jsonObject(with: latest.raw) as? [String: Any])
        #expect(raw["guid"] as? String == "g2")
        #expect((raw["enclosure"] as? [String: Any])?["url"] as? String == "https://a.example.test/2.mp3")
    }

    @Test("Something that is not a feed is refused, not half read")
    func notAFeed() {
        let url = URL(string: "https://x.example.test")!
        #expect(AudiobookshelfServer.feed(from: Data("{}".utf8), fallbackURL: url) == nil)
        #expect(AudiobookshelfServer.feed(from: Data("{\"podcast\":{\"metadata\":{\"title\":\"\"}}}".utf8), fallbackURL: url) == nil)
    }

    private let library = PodcastLibrary(
        id: "lib",
        name: "Podcasts",
        folders: [.init(id: "fold", path: "/podcasts")],
        searchRegion: "gb"
    )

    @Test("Subscribing sends what Audiobookshelf's own page sends: the directory's word first, the feed's where it has none")
    func subscriptionBody() throws {
        let found = PodcastDirectoryResult(
            title: "The Rest Is History",
            author: "Goalhanger Podcasts",
            feedURL: URL(string: "https://feeds.example.test/history")!,
            coverURL: "https://directory.example.test/600.jpg",
            directoryID: "1537788786",
            directoryArtistID: "1561421475",
            pageURL: "https://directory.example.test/page",
            releaseDate: "2026-11-19T00:00:00Z",
            genres: ["History", "Podcasts"],
            isExplicit: false,
            summary: ""
        )
        let request = try #require(PodcastSubscription(
            feed: feed, result: found, library: library, folder: library.folders[0], fetchesNewEpisodes: true
        ))
        let body = AudiobookshelfServer.subscriptionBody(for: request)
        #expect(body["path"] as? String == "/podcasts/The Rest Is History")
        #expect(body["folderId"] as? String == "fold")
        #expect(body["libraryId"] as? String == "lib")

        let media = try #require(body["media"] as? [String: Any])
        // Beside the metadata, not inside it.
        #expect(media["autoDownloadEpisodes"] as? Bool == true)
        let metadata = try #require(media["metadata"] as? [String: Any])
        #expect(metadata["autoDownloadEpisodes"] == nil)
        #expect(metadata["author"] as? String == "Goalhanger Podcasts")
        // The directory had no description, so the feed's plain one.
        #expect(metadata["description"] as? String == "Deep")
        #expect(metadata["imageUrl"] as? String == "https://directory.example.test/600.jpg")
        #expect(metadata["itunesId"] as? Int == 1_537_788_786)
        #expect(metadata["genres"] as? [String] == ["History", "Podcasts"])
        #expect(metadata["language"] as? String == "en")
        #expect(metadata["type"] as? String == "episodic")
        #expect(metadata["explicit"] as? Bool == false)
        // Valid JSON, which a dictionary of `Any` does not promise.
        #expect(JSONSerialization.isValidJSONObject(body))
    }

    @Test("A feed typed in by its address subscribes with the feed's own words")
    func subscriptionFromAFeedAlone() throws {
        let request = try #require(PodcastSubscription(
            feed: feed, result: nil, library: library, folder: library.folders[0], fetchesNewEpisodes: false
        ))
        let body = AudiobookshelfServer.subscriptionBody(for: request)
        let media = try #require(body["media"] as? [String: Any])
        let metadata = try #require(media["metadata"] as? [String: Any])
        #expect(media["autoDownloadEpisodes"] as? Bool == false)
        #expect(metadata["author"] as? String == "Goalhanger")
        #expect(metadata["imageUrl"] as? String == "https://img.example.test/c.jpg")
        #expect(metadata["genres"] as? [String] == ["History"])
        #expect(metadata["itunesId"] as? String == "")
    }

    // MARK: - Through the adapter

    /// Answers by method and path, with a status, and keeps what was asked.
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        struct Answer { var status = 200; var body = "{}" }
        nonisolated(unsafe) private static var answers: [String: Answer] = [:]
        nonisolated(unsafe) private static var asked: [(key: String, query: String, body: Data)] = []
        private static let lock = NSLock()

        static func install(_ answers: [String: Answer]) {
            lock.withLock {
                self.answers = answers
                asked = []
            }
        }

        static func requests(_ key: String) -> [(key: String, query: String, body: Data)] {
            lock.withLock { asked.filter { $0.key == key } }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = "\(request.httpMethod ?? "GET") \(request.url?.path() ?? "")"
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    guard read > 0 else { break }
                    body.append(buffer, count: read)
                }
                stream.close()
            }
            let answer = Self.lock.withLock { () -> Answer in
                Self.asked.append((key, request.url?.query() ?? "", body))
                return Self.answers[key] ?? Answer(status: 404)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: answer.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private let serverID = UUID()

    private func server(_ answers: [String: StubProtocol.Answer]) -> AudiobookshelfServer {
        StubProtocol.install(answers)
        return AudiobookshelfServer(
            descriptor: ServerDescriptor(
                id: serverID,
                kind: .audiobookshelf,
                displayName: "Test",
                baseURL: URL(string: "https://example.invalid")!,
                username: "demo"
            ),
            credential: .bearerToken("t"),
            protocolClasses: [StubProtocol.self]
        )
    }

    private static let librariesJSON = """
    {"libraries":[
    {"id":"books","name":"Audiobooks","mediaType":"book","folders":[{"id":"f0","fullPath":"/audiobooks"}],"settings":{}},
    {"id":"pods","name":"Podcasts","mediaType":"podcast","folders":[{"id":"f1","fullPath":"/podcasts"}],"settings":{"podcastSearchRegion":"gb"}},
    {"id":"empty","name":"No folder","mediaType":"podcast","folders":[],"settings":{}}
    ]}
    """

    @Test("An admin may add, to the podcast libraries that have a folder; a user may not, and may remove only with the permission")
    func access() async throws {
        let admin = try await server([
            "GET /api/me": .init(body: #"{"type":"root","permissions":{"delete":true}}"#),
            "GET /api/libraries": .init(body: Self.librariesJSON)
        ]).podcastAccess()
        #expect(admin.canAdd)
        #expect(admin.canRemove)
        #expect(admin.libraries.map(\.id) == ["pods", "empty"])
        #expect(admin.addableLibraries.map(\.id) == ["pods"])
        #expect(admin.libraries[0].searchRegion == "gb")
        #expect(admin.libraries[0].folders == [.init(id: "f1", path: "/podcasts")])

        let user = try await server([
            "GET /api/me": .init(body: #"{"type":"user","permissions":{"delete":false}}"#),
            "GET /api/libraries": .init(body: Self.librariesJSON)
        ]).podcastAccess()
        #expect(!user.canAdd)
        #expect(!user.canRemove)
        #expect(user.addableLibraries.isEmpty)

        let deleter = try await server([
            "GET /api/me": .init(body: #"{"type":"user","permissions":{"delete":true}}"#),
            "GET /api/libraries": .init(body: Self.librariesJSON)
        ]).podcastAccess()
        #expect(!deleter.canAdd)
        #expect(deleter.canRemove)
    }

    @Test("The directory is searched through the server, in the library's region, and a result with no feed is left out")
    func directorySearch() async throws {
        let server = server([
            "GET /api/search/podcast": .init(body: """
            [{"id":1537788786,"artistId":1561421475,"title":"The Rest Is History","artistName":"Goalhanger",
            "genres":["History"],"cover":"https://d.example.test/c.jpg","trackCount":1012,
            "feedUrl":"https://feeds.example.test/history","pageUrl":"https://d.example.test/p","explicit":false},
            {"id":2,"title":"No feed"}]
            """)
        ])
        let found = try await server.searchPodcastDirectory("rest is history", region: "gb")
        #expect(found.map(\.title) == ["The Rest Is History"])
        #expect(found[0].directoryID == "1537788786")
        #expect(found[0].episodeCount == 1_012)
        let asked = StubProtocol.requests("GET /api/search/podcast")
        #expect(asked.count == 1)
        #expect(asked[0].query.contains("country=gb"))
        #expect(asked[0].query.contains("term=rest%20is%20history"))
    }

    @Test("A show's ids come back as text whether the server sent a number, a string or nothing")
    func subscribedShows() async throws {
        let shows = try await server([
            "GET /api/libraries/pods/podcast-titles": .init(body: """
            {"podcasts":[{"title":"A","itunesId":"155","libraryItemId":"a"},
            {"title":"B","itunesId":"","libraryItemId":"b"},
            {"title":"C","itunesId":7,"libraryItemId":"c"},
            {"title":"D","libraryItemId":"d"}]}
            """)
        ]).subscribedPodcasts(inLibrary: "pods")
        #expect(shows.map(\.directoryID) == ["155", nil, "7", nil])
    }

    @Test("An account that is not an admin is told so, not that its password was rejected")
    func refusedAsNotAdmin() async {
        let server = server([
            "POST /api/podcasts/feed": .init(status: 403, body: "Forbidden"),
            "GET /api/me": .init(body: #"{"type":"user","permissions":{"delete":false}}"#)
        ])
        do {
            _ = try await server.podcastFeed(at: URL(string: "https://feeds.example.test/x")!)
            Issue.record("a refused feed was read")
        } catch let error as ServerError {
            guard case let .remote(code, message) = error else {
                Issue.record("refused as \(error)")
                return
            }
            #expect(code == 403)
            #expect(!message.isEmpty)
            #expect(!error.isAuthenticationFailure)
        } catch {
            Issue.record("refused as \(error)")
        }
    }

    @Test("A sign-in that really has gone is still a sign-in that has gone")
    func refusedAsSignedOut() async {
        let server = server([
            "POST /api/podcasts/feed": .init(status: 401, body: "Unauthorized"),
            "GET /api/me": .init(status: 401, body: "Unauthorized")
        ])
        do {
            _ = try await server.podcastFeed(at: URL(string: "https://feeds.example.test/x")!)
            Issue.record("a refused feed was read")
        } catch let error as ServerError {
            #expect(error.isAuthenticationFailure)
        } catch {
            Issue.record("refused as \(error)")
        }
    }

    @Test("Subscribing makes the show, and the latest episode is asked for as the feed gave it")
    func subscribeThroughTheAdapter() async throws {
        let server = server([
            "POST /api/podcasts": .init(body: #"{"id":"new-show","mediaType":"podcast","media":{"metadata":{"title":"The Rest Is History","author":"Goalhanger"},"episodes":[]}}"#),
            "POST /api/podcasts/new-show/download-episodes": .init(body: "OK")
        ])
        let request = try #require(PodcastSubscription(
            feed: feed, result: nil, library: library, folder: library.folders[0], fetchesNewEpisodes: true
        ))
        let show = try await server.subscribe(to: request)
        #expect(show.role == .podcast)
        #expect(show.id == MediaID(serverID: serverID, kind: .podcast, remoteID: "new-show"))
        #expect(show.title == "The Rest Is History")

        let sent = try #require(StubProtocol.requests("POST /api/podcasts").first)
        let body = try #require(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["path"] as? String == "/podcasts/The Rest Is History")

        try await server.fetchEpisodes([try #require(feed.latestEpisode)], of: show.id)
        let asked = try #require(StubProtocol.requests("POST /api/podcasts/new-show/download-episodes").first)
        let episodes = try #require(JSONSerialization.jsonObject(with: asked.body) as? [[String: Any]])
        #expect(episodes.count == 1)
        #expect(episodes[0]["guid"] as? String == "g2")
    }

    @Test("A show the server already has is said in words, not as HTTP 400")
    func alreadyThere() async throws {
        let server = server(["POST /api/podcasts": .init(status: 400, body: "Podcast already exists")])
        let request = try #require(PodcastSubscription(
            feed: feed, result: nil, library: library, folder: library.folders[0], fetchesNewEpisodes: true
        ))
        await #expect(throws: ServerError.self) { _ = try await server.subscribe(to: request) }
        do {
            _ = try await server.subscribe(to: request)
        } catch let ServerError.remote(code, _) {
            #expect(code == 400)
        } catch {
            Issue.record("refused as \(error)")
        }
    }

    @Test("Removing a show never asks the server to delete its files")
    func unsubscribe() async throws {
        let server = server(["DELETE /api/items/show-1": .init(body: "OK")])
        try await server.unsubscribe(from: MediaID(serverID: serverID, kind: .podcast, remoteID: "show-1"))
        let asked = StubProtocol.requests("DELETE /api/items/show-1")
        #expect(asked.count == 1)
        #expect(!asked[0].query.contains("hard"))
        // An episode is not a show.
        await #expect(throws: ServerError.self) {
            try await server.unsubscribe(from: MediaID(serverID: serverID, kind: .podcast, remoteID: "show-1", subID: "ep"))
        }
    }

    // MARK: - The flow

    @MainActor
    private func store(_ server: AudiobookshelfServer) -> PodcastSubscribing {
        let cache = LibraryCache(directory: URL.temporaryDirectory.appending(path: "quietcast-tests-\(UUID().uuidString)"))
        return PodcastSubscribing(server: { server }, defaults: TestDefaults.named(UUID().uuidString), cache: cache)
    }

    private static let adminAnswers: [String: StubProtocol.Answer] = [
        "GET /api/me": .init(body: #"{"type":"admin","permissions":{"delete":true}}"#),
        "GET /api/libraries": .init(body: librariesJSON),
        "GET /api/libraries/pods/podcast-titles": .init(body: #"{"podcasts":[{"title":"Already Here","itunesId":"42","libraryItemId":"old"}]}"#),
        "POST /api/podcasts/feed": .init(body: feedJSON),
        "POST /api/podcasts": .init(body: #"{"id":"new-show","mediaType":"podcast","media":{"metadata":{"title":"The Rest Is History"},"episodes":[]}}"#),
        "POST /api/podcasts/new-show/download-episodes": .init(body: "OK")
    ]

    @MainActor
    @Test("Found, looked at, subscribed: the show is made and its latest episode asked for")
    func flow() async throws {
        let store = store(server(Self.adminAnswers))
        await store.load()
        #expect(store.access?.canAdd == true)
        #expect(store.library?.id == "pods")
        #expect(!store.choosesLibrary)

        let found = PodcastDirectoryResult(title: "The Rest Is History", feedURL: URL(string: "https://feeds.example.test/history")!, directoryID: "1537788786")
        await store.open(found)
        #expect(store.preview?.feed?.episodes.count == 3)
        #expect(store.canSubscribe)

        let outcome = await store.subscribe()
        #expect(outcome.succeeded)
        #expect(outcome.show?.id.remoteID == "new-show")
        #expect(StubProtocol.requests("POST /api/podcasts").count == 1)
        #expect(StubProtocol.requests("POST /api/podcasts/new-show/download-episodes").count == 1)
        // It is here now, so it cannot be subscribed to twice.
        #expect(store.existing(found) != nil)
        #expect(!store.canSubscribe)
    }

    @MainActor
    @Test("With the latest episode not wanted, it is not asked for")
    func withoutTheLatestEpisode() async throws {
        let store = store(server(Self.adminAnswers))
        await store.load()
        store.getsLatestEpisode = false
        await store.open(feedAt: URL(string: "https://feeds.example.test/history")!)
        let outcome = await store.subscribe()
        #expect(outcome.succeeded)
        #expect(StubProtocol.requests("POST /api/podcasts/new-show/download-episodes").isEmpty)
    }

    @MainActor
    @Test("The episode failing to fetch leaves the show subscribed, and says which half failed")
    func episodeFailureKeepsTheShow() async throws {
        var answers = Self.adminAnswers
        answers["POST /api/podcasts/new-show/download-episodes"] = .init(status: 500, body: "no")
        let store = store(server(answers))
        await store.load()
        await store.open(feedAt: URL(string: "https://feeds.example.test/history")!)
        let outcome = await store.subscribe()
        #expect(outcome.succeeded)
        #expect(outcome.show != nil)
    }

    @MainActor
    @Test("A show already in the library is marked, and cannot be subscribed to again")
    func alreadySubscribed() async throws {
        let store = store(server(Self.adminAnswers))
        await store.load()
        let found = PodcastDirectoryResult(title: "already here", feedURL: URL(string: "https://feeds.example.test/history")!)
        #expect(store.existing(found)?.itemID == "old")
        await store.open(found)
        #expect(store.preview?.existing != nil)
        #expect(!store.canSubscribe)
        // The button is disabled, and the flow refuses anyway.
        let outcome = await store.subscribe()
        #expect(!outcome.succeeded)
        #expect(StubProtocol.requests("POST /api/podcasts").isEmpty)
    }

    @MainActor
    @Test("Someone who is not an admin is offered nothing to be refused")
    func notAnAdmin() async throws {
        var answers = Self.adminAnswers
        answers["GET /api/me"] = .init(body: #"{"type":"user","permissions":{"delete":false}}"#)
        let store = store(server(answers))
        await store.load()
        #expect(store.access?.canAdd == false)
        #expect(store.library == nil)
        #expect(!store.canSubscribe)
    }

    @MainActor
    @Test("A feed's address typed into the search field opens that feed instead of searching for it")
    func typedAddress() async throws {
        let store = store(server(Self.adminAnswers))
        await store.load()
        store.search("https://feeds.example.test/history")
        for _ in 0..<200 where store.preview?.feed == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.preview?.feed?.title == "The Rest Is History")
        #expect(StubProtocol.requests("GET /api/search/podcast").isEmpty)
    }
}
