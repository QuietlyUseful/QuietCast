import Foundation
import Testing
@testable import QuietCastCore

@Suite("Audiobookshelf adapter")
struct AudiobookshelfTests {

    private func decodeLogin(_ json: String) throws -> AudiobookshelfServer.LoginResponse {
        try JSONDecoder().decode(AudiobookshelfServer.LoginResponse.self, from: Data(json.utf8))
    }

    @Test("Reads the short-lived token from servers on 2.26 and later")
    func decodesAccessToken() throws {
        let json = """
        {"user":{"id":"root","username":"jacob","accessToken":"new-style-token",
          "refreshToken":"refresh-me","type":"root"},
         "userDefaultLibraryId":"lib_abc"}
        """
        let response = try decodeLogin(json)

        #expect(response.token == "new-style-token")
        #expect(response.isShortLived)
        // A short-lived token is stored with its refresh token, or it simply
        // expires and every request starts returning 401.
        #expect(response.credential == .audiobookshelfTokens(access: "new-style-token", refresh: "refresh-me"))
    }

    @Test("Reads the token from older servers")
    func decodesLegacyToken() throws {
        let json = """
        {"user":{"id":"root","username":"jacob","token":"old-style-token","type":"root"},
         "userDefaultLibraryId":"lib_abc"}
        """
        #expect(try decodeLogin(json).token == "old-style-token")
    }

    @Test("Prefers the long-lived token when a server offers both")
    func prefersLongLivedToken() throws {
        // Deliberately the opposite of the first attempt. `accessToken` expires
        // in hours; `token` does not. Preferring the short-lived one is what
        // made sign-in break a day after connecting.
        let json = """
        {"user":{"accessToken":"short-lived","token":"long-lived"}}
        """
        let response = try decodeLogin(json)

        #expect(response.token == "long-lived")
        #expect(!response.isShortLived)
    }

    @Test("A long-lived token needs no refresh machinery")
    func legacyTokenStoresPlainly() throws {
        let json = """
        {"user":{"token":"long-lived"}}
        """
        #expect(try decodeLogin(json).credential == .bearerToken("long-lived"))
    }

    @Test("A short-lived token with no refresh token is still stored as refreshable")
    func shortLivedWithoutRefresh() throws {
        // So the adapter reports credentialsRejected and the setup screen asks
        // for the password, rather than retrying an expired token forever.
        let json = """
        {"user":{"accessToken":"short-lived"}}
        """
        let credential = try decodeLogin(json).credential

        #expect(credential == .audiobookshelfTokens(access: "short-lived", refresh: nil))
        #expect(credential.refreshToken == nil)
        #expect(credential.accessToken == "short-lived")
    }

    @Test("A response carrying no token at all fails loudly")
    func rejectsTokenlessResponse() {
        let json = """
        {"user":{"id":"root","username":"jacob"}}
        """
        #expect(throws: (any Error).self) {
            try decodeLogin(json)
        }
    }

    // MARK: - Play sessions

    private func url(_ path: String) -> URL? {
        URL(string: "https://books.example.test" + path)
    }

    @Test("A multi-file book becomes one continuous timeline")
    func multiPartTimeline() throws {
        // This is the case the whole Timeline abstraction exists for, and the
        // acceptance test for Phase 1's design.
        let json = """
        {"id":"play_1","libraryItemId":"li_1","mediaType":"book","duration":5400,
         "audioTracks":[
           {"index":1,"startOffset":0,"duration":1800,"contentUrl":"/api/items/li_1/file/1","mimeType":"audio/mpeg"},
           {"index":2,"startOffset":1800,"duration":1800,"contentUrl":"/api/items/li_1/file/2","mimeType":"audio/mpeg"},
           {"index":3,"startOffset":3600,"duration":1800,"contentUrl":"/api/items/li_1/file/3","mimeType":"audio/mpeg"}],
         "chapters":[{"id":0,"start":0,"end":2700,"title":"One"},
                     {"id":1,"start":2700,"end":5400,"title":"Two"}]}
        """
        let session = try JSONDecoder().decode(ABSPlaybackSession.self, from: Data(json.utf8))
        let timeline = session.timeline(resolvingURL: url)

        #expect(timeline.parts.count == 3)
        #expect(timeline.duration == 5400)
        #expect(timeline.parts.map(\.startOffset) == [0, 1800, 3600])

        // A position two thirds through the book lands in the third file.
        let located = timeline.locate(3_700)
        #expect(located?.part.index == 2)
        #expect(located?.offsetInPart == 100)

        // Chapters straddle file boundaries, which is the norm for books.
        #expect(session.domainChapters.count == 2)
        #expect(session.domainChapters[1].start == 2700)
    }

    @Test("Tracks arriving out of order are placed by their own offsets")
    func ordersTracksByOffset() throws {
        // ABS is the authority on where each file sits; offsets are used as
        // given rather than recomputed from the array order.
        let json = """
        {"audioTracks":[
          {"index":2,"startOffset":600,"duration":600,"contentUrl":"/b"},
          {"index":1,"startOffset":0,"duration":600,"contentUrl":"/a"}]}
        """
        let timeline = try JSONDecoder()
            .decode(ABSPlaybackSession.self, from: Data(json.utf8))
            .timeline(resolvingURL: url)

        #expect(timeline.parts.map(\.startOffset) == [0, 600])
        #expect(timeline.parts[0].source.url.path() == "/a")
    }

    @Test("A single-file book is the same degenerate case as a song")
    func singleFileBook() throws {
        let json = """
        {"duration":3600,"audioTracks":[{"index":1,"startOffset":0,"duration":3600,"contentUrl":"/whole"}]}
        """
        let timeline = try JSONDecoder()
            .decode(ABSPlaybackSession.self, from: Data(json.utf8))
            .timeline(resolvingURL: url)

        #expect(timeline.isSinglePart)
        #expect(timeline.duration == 3600)
    }

    @Test("Zero-length tracks are dropped rather than queued")
    func dropsUnplayableTracks() throws {
        // A zero-length part cannot be played and would only confuse the cursor.
        let json = """
        {"audioTracks":[
          {"index":1,"startOffset":0,"duration":600,"contentUrl":"/a"},
          {"index":2,"startOffset":600,"duration":0,"contentUrl":"/empty"},
          {"index":3,"startOffset":600,"duration":600,"contentUrl":"/c"}]}
        """
        let timeline = try JSONDecoder()
            .decode(ABSPlaybackSession.self, from: Data(json.utf8))
            .timeline(resolvingURL: url)

        #expect(timeline.parts.count == 2)
        #expect(timeline.duration == 1200)
    }

    @Test("A session with no playable tracks yields an empty timeline")
    func emptySession() throws {
        let json = """
        {"audioTracks":[]}
        """
        let timeline = try JSONDecoder()
            .decode(ABSPlaybackSession.self, from: Data(json.utf8))
            .timeline(resolvingURL: url)

        // The adapter turns this into a thrown error rather than silent silence.
        #expect(timeline.isEmpty)
    }

    @Test("Chapters missing a title get a usable one")
    func chapterFallbackTitles() throws {
        let json = """
        {"audioTracks":[],"chapters":[{"start":0,"end":100},{"start":100,"end":200,"title":"Named"}]}
        """
        let chapters = try JSONDecoder()
            .decode(ABSPlaybackSession.self, from: Data(json.utf8))
            .domainChapters

        #expect(chapters[0].title == "Chapter 1")
        #expect(chapters[1].title == "Named")
    }

    // MARK: - Library items

    @Test("Decodes a paged library listing")
    func decodesLibraryItems() throws {
        let json = """
        {"results":[
          {"id":"li_1","mediaType":"book","numFiles":3,
           "media":{"duration":5400,"numTracks":3,
             "metadata":{"title":"The Long Corridor","authorName":"Wren Aldous"}}},
          {"id":"li_2","mediaType":"book",
           "media":{"metadata":{"title":"Salt and Circuit","authorName":"Priya Nakamura"}}}],
         "total":42,"page":0,"limit":2}
        """
        let response = try JSONDecoder().decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))

        #expect(response.results.map(\.title) == ["The Long Corridor", "Salt and Circuit"])
        #expect(response.results[0].subtitle == "Wren Aldous")
        #expect(response.results[0].duration == 5400)
        #expect(response.total == 42)
        #expect(response.hasMore(loadedSoFar: 2))
        #expect(!response.hasMore(loadedSoFar: 42))
    }

    @Test("Tolerates the fields a sparse item omits")
    func decodesSparseItem() throws {
        let json = """
        {"results":[{"id":"li_9"}],"total":1}
        """
        let item = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0]

        #expect(item.title == "Untitled")
        #expect(item.subtitle == nil)
        #expect(item.duration == nil)
    }

    @Test("A podcast uses author where a book uses authorName")
    func podcastAuthorFallback() throws {
        let json = """
        {"results":[{"id":"li_p","mediaType":"podcast",
          "media":{"metadata":{"title":"Field Notes","author":"Slow Signal"},
            "episodes":[{"id":"ep_1","title":"Low Tide","audioFile":{"duration":1920}}]}}]}
        """
        let item = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0]

        #expect(item.subtitle == "Slow Signal")
        #expect(item.media?.episodes?.first?.duration == 1920)
    }

    @Test("Playback title resolves to the episode, not the show")
    func playbackTitleResolvesEpisode() throws {
        // A play session only ever carries the show's own item id — the
        // episode lives in MediaID.subID — so without consulting the episode
        // list here, every episode of "Field Notes" reports as "Field Notes",
        // which is exactly what turned up as one undifferentiated title on
        // both the Now Playing screen and the Downloads list.
        let json = """
        {"results":[{"id":"li_p","mediaType":"podcast",
          "media":{"metadata":{"title":"Field Notes","author":"Slow Signal"},
            "episodes":[
              {"id":"ep_1","title":"Low Tide"},
              {"id":"ep_2","title":"High Water"}]}}]}
        """
        let item = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0]

        let first = item.playbackTitle(episodeID: "ep_1")
        #expect(first.title == "Low Tide")
        #expect(first.subtitle == "Field Notes")

        let second = item.playbackTitle(episodeID: "ep_2")
        #expect(second.title == "High Water")
        #expect(second.subtitle == "Field Notes")

        // A book (no episode id) is unaffected — its own title/subtitle pass
        // straight through.
        let whole = item.playbackTitle(episodeID: nil)
        #expect(whole.title == "Field Notes")
        #expect(whole.subtitle == "Slow Signal")
    }

    @Test("An unknown episode id falls back to the show rather than throwing")
    func playbackTitleUnknownEpisode() throws {
        let json = """
        {"results":[{"id":"li_p","media":{"metadata":{"title":"Field Notes"},
          "episodes":[{"id":"ep_1","title":"Low Tide"}]}}]}
        """
        let item = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0]

        let resolved = item.playbackTitle(episodeID: "ep_missing")
        #expect(resolved.title == "Field Notes")
    }

    @Test("A title already known from a browse entry is trusted over a fresh id-only lookup")
    func playbackItemTrustsKnownTitle() throws {
        // Found from a real download: a play session's `subID` genuinely
        // matched no episode in `media.episodes` — an id-namespace mismatch
        // between whichever endpoint produced the entry and the one
        // `libraryItem` re-fetches — so `playbackTitle` fell back to the
        // show's own title, and that wrong title was what the download
        // permanently saved. `resolvedTitle` is the fix: it never even
        // consults the fallback once a caller already resolved the entry
        // correctly, so a disagreeing (or entirely absent) item cannot
        // corrupt what a browse had already got right.
        let json = """
        {"results":[{"id":"li_p","media":{"metadata":{"title":"Smosh Reads Reddit Stories",
          "author":"Smosh"},"episodes":[{"id":"ep_other","title":"Unrelated episode"}]}}]}
        """
        let mismatchedItem = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0]

        let known = (
            title: "We Saved These Stories For Them w/ The Basement Yard",
            subtitle: "Smosh Reads Reddit Stories" as String?
        )

        let resolved = AudiobookshelfServer.resolvedTitle(
            known: known,
            fallback: mismatchedItem,
            episodeID: "ep_this_session_downloaded"
        )
        #expect(resolved.title == known.title)
        #expect(resolved.subtitle == known.subtitle)

        // The old, unfixed shape: without a known title, a mismatched
        // `episodeID` still falls back to the show — which is exactly what
        // corrupted the download this test is named after.
        let unfixed = AudiobookshelfServer.resolvedTitle(
            known: nil,
            fallback: mismatchedItem,
            episodeID: "ep_this_session_downloaded"
        )
        #expect(unfixed.title == "Smosh Reads Reddit Stories")
    }

    @Test("Episodes carry a published date for the line under the title")
    func episodePublishedDate() throws {
        // The show's name is already the screen you are on; the date is what
        // tells you whether you have heard it.
        let json = """
        {"results":[{"id":"li_p","mediaType":"podcast","media":{"metadata":{"title":"Field Notes"},
          "episodes":[{"id":"ep_1","title":"Low Tide","publishedAt":1767225600000,
            "audioFile":{"duration":1920}}]}}]}
        """
        let episode = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0].media?.episodes?.first

        #expect(episode?.publishedDate == Date(timeIntervalSince1970: 1_767_225_600))
    }

    @Test("An episode with no published date says nothing rather than lying")
    func episodeWithoutDate() throws {
        let json = """
        {"results":[{"id":"li_p","media":{"episodes":[{"id":"ep_1","title":"Untitled"}]}}]}
        """
        let episode = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0].media?.episodes?.first

        #expect(episode?.publishedDate == nil)
    }

    @Test("An episode entry is captioned with its show, never with a rendered date")
    func episodeEntriesCarryTheShowName() throws {
        // The bug: `subtitle` was `publishedDescription` — "2 hr ago",
        // measured against the clock at the moment of the browse and then
        // stored. `LibraryCache` keeps a `MediaEntry`, `DownloadManager`
        // copies its subtitle onto the manifest, and `DownloadGrouping` titles
        // a show's whole group from that subtitle, so a download made two
        // hours after an episode was published was captioned "2 hr ago" for as
        // long as it stayed on the device — and named the show's row that too.
        //
        // Two episodes, published a week apart: with the unfixed code their
        // subtitles differ from each other and from the show. With the fix
        // both are the show's name and the *date* is what differs.
        let json = """
        {"id":"li_p","mediaType":"podcast","media":{"metadata":{"title":"Field Notes"},
          "episodes":[
            {"id":"ep_1","title":"Low Tide","publishedAt":1767225600000,"audioFile":{"duration":1920}},
            {"id":"ep_2","title":"High Tide","publishedAt":1767830400000,"audioFile":{"duration":1800}}]}}
        """
        let item = try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
        let serverID = UUID()

        let entries = AudiobookshelfServer.episodeEntries(
            of: item,
            itemID: "li_p",
            serverID: serverID
        )

        #expect(entries.count == 2)
        // Newest first — a podcast is a feed.
        #expect(entries.map(\.title) == ["High Tide", "Low Tide"])
        #expect(entries.allSatisfy { $0.subtitle == "Field Notes" })
        #expect(entries[0].publishedAt == Date(timeIntervalSince1970: 1_767_830_400))
        #expect(entries[1].publishedAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(entries[0].id.subID == "ep_2")
        #expect(entries.allSatisfy { $0.role == .episode })
    }

    @Test("Episodes carry a sortable publish date, so shows can be merged")
    func episodeSortDate() throws {
        // Home merges episodes from several shows into one newest-first shelf,
        // which needs a real date rather than each show's own ordering.
        let json = """
        {"results":[{"id":"li_p","media":{"episodes":[
          {"id":"ep_1","title":"Old","publishedAt":1700000000000},
          {"id":"ep_2","title":"New","publishedAt":1767225600000}]}}]}
        """
        let episodes = try JSONDecoder()
            .decode(ABSLibraryItemsResponse.self, from: Data(json.utf8))
            .results[0].media?.episodes ?? []

        let newest = episodes.max { ($0.publishedDate ?? .distantPast) < ($1.publishedDate ?? .distantPast) }
        #expect(newest?.title == "New")
        #expect(episodes.first?.publishedDate != nil)
    }

    @Test("Progress timestamps convert from milliseconds")
    func progressTimestamps() throws {
        let json = """
        {"libraryItemId":"li_1","currentTime":1234.5,"duration":5400,
         "progress":0.22,"isFinished":false,"lastUpdate":1767225600000}
        """
        let progress = try JSONDecoder().decode(ABSMediaProgress.self, from: Data(json.utf8))

        #expect(progress.currentTime == 1234.5)
        #expect(progress.updatedAt.timeIntervalSince1970 == 1_767_225_600)
    }

    @Test("Maps Audiobookshelf media types onto media kinds")
    func mapsMediaTypes() {
        #expect(AudiobookshelfServer.kind(forMediaType: "book") == .audiobook)
        #expect(AudiobookshelfServer.kind(forMediaType: "podcast") == .podcast)
        #expect(AudiobookshelfServer.kind(forMediaType: "Book") == .audiobook)
        #expect(AudiobookshelfServer.kind(forMediaType: "PODCAST") == .podcast)
    }

    @Test("An unrecognised library type is dropped rather than guessed")
    func dropsUnknownMediaTypes() {
        // Guessing would put items in a library that cannot browse them.
        #expect(AudiobookshelfServer.kind(forMediaType: "video") == nil)
        #expect(AudiobookshelfServer.kind(forMediaType: "") == nil)
    }

    // MARK: - Chapters without a play session

    @Test("An expanded book item carries its chapters")
    func decodesChaptersFromTheItem() throws {
        // The book's page lists chapters without opening a play session: a
        // session is a record the server keeps, and creating one every time
        // somebody looks at a book would fill their history with sessions of
        // zero seconds.
        let json = """
        {
          "id": "bk-1",
          "mediaType": "book",
          "media": {
            "metadata": { "title": "The Long Corridor", "authorName": "Wren Aldous" },
            "duration": 3600,
            "numChapters": 3,
            "chapters": [
              { "id": 0, "start": 0, "end": 1200, "title": "One" },
              { "id": 1, "start": 1200, "end": 2400, "title": "Two" },
              { "start": 2400, "end": 3600 }
            ]
          }
        }
        """
        let item = try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
        let chapters = (item.media?.chapters ?? []).domainChapters

        #expect(chapters.count == 3)
        #expect(chapters[0].title == "One")
        #expect(chapters[1].start == 1_200)
        // A chapter with neither id nor title still has to be distinct, because
        // the list is keyed on it.
        #expect(chapters[2].title == "Chapter 3")
        #expect(chapters[2].id == 2)
        #expect(Set(chapters.map(\.id)).count == 3)
    }

    @Test("A book with no chapter marks reports none rather than failing")
    func toleratesMissingChapters() throws {
        let json = """
        { "id": "bk-2", "mediaType": "book", "media": { "duration": 3600 } }
        """
        let item = try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
        let chapters = (item.media?.chapters ?? []).domainChapters
        #expect(chapters.isEmpty)
    }

    /// **This used to assert that an episode has none, and it was wrong.**
    /// Chapters belong to the *file*, not to the library item: a publisher who
    /// ships marks inside an episode's audio has them, and Audiobookshelf puts
    /// them on `media.episodes[].chapters`. The old `chapters(for:)` returned
    /// `[]` for any id carrying a `subID`, so the only place this app could
    /// ever see an episode's marks was the play session `playbackItem` opens —
    /// making "list the chapters" and "record a listen on the server" the same
    /// request, which is exactly the coupling `MediaServer.chapters(for:)` was
    /// added to break. The request-count half of this is in
    /// `ServerRequestEconomyTests`.
    @Test("An episode's own chapter marks are read from the show's item")
    func readsEpisodeChapters() throws {
        let json = """
        { "id": "show-1", "mediaType": "podcast", "media": { "episodes": [
            { "id": "ep-4", "title": "Elsewhere", "chapters": [
                { "id": 0, "start": 0, "end": 90, "title": "Cold open" } ] },
            { "id": "ep-5", "title": "Part five", "chapters": [
                { "id": 0, "start": 0, "end": 60, "title": "Intro" },
                { "id": 1, "start": 60, "end": 2400, "title": "The interview" } ] } ] } }
        """
        let item = try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
        let episode = item.media?.episodes?.first { $0.id == "ep-5" }
        let chapters = (episode?.chapters ?? []).domainChapters

        #expect(chapters.map(\.title) == ["Intro", "The interview"])
        // The *right* episode's — answering from the show, or from whichever
        // episode came first, is the mistake this shape invites.
        #expect(chapters.first?.end == 60)
    }

    @Test("An episode with no marks reports none rather than failing")
    func toleratesEpisodesWithoutChapters() throws {
        let json = """
        { "id": "show-2", "mediaType": "podcast", "media": { "episodes": [
            { "id": "ep-1", "title": "Part one" } ] } }
        """
        let item = try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
        let episode = item.media?.episodes?.first
        let chapters = (episode?.chapters ?? []).domainChapters
        #expect(episode?.title == "Part one")
        #expect(chapters.isEmpty)
    }

    // MARK: - Bookmarks

    @Test("A podcast episode is refused a bookmark rather than given the show's")
    func refusesEpisodeBookmarks() async throws {
        // Audiobookshelf keys bookmarks by library item, and a podcast's library
        // item is the *show*. Every episode of a show would therefore share one
        // list: a mark saved forty minutes into episode five would appear in
        // episode six and seek to a moment that means nothing there.
        let owner = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "ABS",
            baseURL: URL(string: "https://example.test")!,
            username: "jacob"
        )
        let server = AudiobookshelfServer(descriptor: owner, credential: .bearerToken("t"))
        let episode = MediaID(serverID: owner.id, kind: .podcast, remoteID: "show-1", subID: "ep-5")

        // No request is made at all — refused before the network, so this holds
        // with nothing to talk to.
        let bookmarks = try await server.bookmarks(for: episode)
        #expect(bookmarks.isEmpty)

        await #expect(throws: ServerError.self) {
            _ = try await server.addBookmark(episode, at: 2_400, title: "Good bit")
        }
    }

    // MARK: - Playlists

    @Test("Audiobookshelf refuses to create or edit playlists")
    func refusesPlaylistEditing() async throws {
        // Audiobookshelf's own `capabilities.supportsPlaylistEditing` is
        // `false` — this is the adapter never overriding the protocol's
        // default, which is what actually enforces that.
        let owner = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "ABS",
            baseURL: URL(string: "https://example.test")!,
            username: "jacob"
        )
        let server = AudiobookshelfServer(descriptor: owner, credential: .bearerToken("t"))
        let playlist = MediaID(serverID: owner.id, kind: .music, remoteID: "pl-1")
        let track = MediaID(serverID: owner.id, kind: .music, remoteID: "tr-1")

        // No request is made at all — refused before the network.
        await #expect(throws: ServerError.self) {
            _ = try await server.createPlaylist(name: "New playlist")
        }
        await #expect(throws: ServerError.self) {
            try await server.addToPlaylist(playlist, trackID: track)
        }
        await #expect(throws: ServerError.self) {
            try await server.removeFromPlaylist(playlist, songIndex: 0)
        }
    }
}
