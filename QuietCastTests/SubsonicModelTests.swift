import Foundation
import Testing
@testable import QuietCastCore

@Suite("Subsonic response decoding")
struct SubsonicModelTests {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    // MARK: - Artists

    @Test("Flattens artists out of their alphabetical index buckets")
    func decodesArtists() throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"ignoredArticles":"The El La",
          "index":[
            {"name":"F","artist":[{"id":"ar-1","name":"Fern Hollow","albumCount":2,"coverArt":"ar-1"}]},
            {"name":"M","artist":[
              {"id":"ar-2","name":"Mono Atlas","albumCount":3,"coverArt":"ar-2","starred":"2026-01-02T10:00:00.000Z"},
              {"id":"ar-3","name":"Mute Choir","albumCount":1}
            ]}
          ]}}}
        """
        let response = try decode(SubsonicArtistsResponse.self, json)

        #expect(response.artists.map(\.name) == ["Fern Hollow", "Mono Atlas", "Mute Choir"])
        #expect(response.artists[1].isFavourite)
        #expect(!response.artists[0].isFavourite)
        #expect(response.artists[2].coverArt == nil)
    }

    @Test("An empty library decodes to no artists, not a failure")
    func decodesEmptyArtists() throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":[]}}}
        """
        #expect(try decode(SubsonicArtistsResponse.self, json).artists.isEmpty)
    }

    // MARK: - The single-element quirk

    @Test("Accepts a one-element list sent as a bare object")
    func decodesSingleObjectAsList() throws {
        // The JSON mapping is generated from XML, and implementations disagree
        // about whether a single child is an array. A library holding exactly one
        // album must not fail to decode.
        let json = """
        {"subsonic-response":{"status":"ok","artists":{
          "index":{"name":"M","artist":{"id":"ar-1","name":"Mono Atlas","albumCount":1}}}}}
        """
        let response = try decode(SubsonicArtistsResponse.self, json)
        #expect(response.artists.map(\.name) == ["Mono Atlas"])
    }

    @Test("Accepts a one-element album list sent as a bare object")
    func decodesSingleAlbumObject() throws {
        let json = """
        {"subsonic-response":{"status":"ok","albumList2":{
          "album":{"id":"al-1","name":"Night Drive","artist":"Mono Atlas"}}}}
        """
        #expect(try decode(SubsonicAlbumListResponse.self, json).albums.count == 1)
    }

    // MARK: - Albums and songs

    @Test("Decodes an album with its tracks")
    func decodesAlbum() throws {
        let json = """
        {"subsonic-response":{"status":"ok","album":{
          "id":"al-1","name":"Night Drive","artist":"Mono Atlas","artistId":"ar-2",
          "coverArt":"al-1","songCount":2,"duration":432,"year":2024,"genre":"Ambient",
          "song":[
            {"id":"tr-1","title":"Halflight","album":"Night Drive","albumId":"al-1",
             "artist":"Mono Atlas","artistId":"ar-2","track":1,"duration":204,
             "suffix":"flac","contentType":"audio/flac","bitRate":1024,"size":26214400},
            {"id":"tr-2","title":"Low Orbit","track":2,"duration":228,"starred":"2026-02-01T09:00:00.000Z"}
          ]}}}
        """
        let album = try decode(SubsonicAlbumResponse.self, json).album

        #expect(album.name == "Night Drive")
        #expect(album.year == 2024)
        #expect(album.song.count == 2)
        #expect(album.song[0].duration == 204)
        #expect(album.song[0].suffix == "flac")
        #expect(!album.song[0].isFavourite)
        #expect(album.song[1].isFavourite)
        // A track that inherits its album's art omits the field entirely.
        #expect(album.song[1].coverArt == nil)
    }

    @Test("Tolerates the optional fields Navidrome omits")
    func decodesSparseSong() throws {
        let json = """
        {"subsonic-response":{"status":"ok","album":{"id":"al-1","name":"Field Recordings",
          "song":[{"id":"tr-9","title":"Untitled"}]}}}
        """
        let album = try decode(SubsonicAlbumResponse.self, json).album

        #expect(album.song[0].title == "Untitled")
        #expect(album.song[0].duration == nil)
        #expect(album.song[0].artist == nil)
        #expect(album.artist == nil)
        #expect(album.duration == nil)
    }

    @Test("An album with no tracks listed decodes to an empty track list")
    func decodesAlbumWithoutSongs() throws {
        let json = """
        {"subsonic-response":{"status":"ok","album":{"id":"al-1","name":"Night Drive"}}}
        """
        #expect(try decode(SubsonicAlbumResponse.self, json).album.song.isEmpty)
    }

    @Test("Shows the primary credit rather than every featured performer")
    func prefersAlbumArtist() throws {
        // Navidrome puts every credited performer in `artist`, which turns a
        // one-line row into noise on a collaboration.
        let json = """
        {"subsonic-response":{"status":"ok","album":{"id":"al-1","name":"Split",
          "song":[
            {"id":"tr-1","title":"Together","artist":"Mono Atlas feat. Fern Hollow, Given Sun & Reed",
             "albumArtist":"Mono Atlas"},
            {"id":"tr-2","title":"Alone","artist":"Mono Atlas"}
          ]}}}
        """
        let songs = try decode(SubsonicAlbumResponse.self, json).album.song

        #expect(songs[0].displayArtist == "Mono Atlas")
        // Falls back when the server does not distinguish them.
        #expect(songs[1].displayArtist == "Mono Atlas")
    }

    @Test("A track with no artist at all reports none")
    func displayArtistCanBeAbsent() throws {
        let json = """
        {"subsonic-response":{"status":"ok","album":{"id":"al-1","name":"Field",
          "song":[{"id":"tr-1","title":"Untitled"}]}}}
        """
        #expect(try decode(SubsonicAlbumResponse.self, json).album.song[0].displayArtist == nil)
    }

    // MARK: - Playlists, favourites, search

    @Test("Decodes playlists")
    func decodesPlaylists() throws {
        let json = """
        {"subsonic-response":{"status":"ok","playlists":{"playlist":[
          {"id":"pl-1","name":"Evening Wind Down","songCount":24,"duration":5400,"owner":"jacob"},
          {"id":"pl-2","name":"Focus, No Words","songCount":41,"duration":9000,"owner":"jacob"}
        ]}}}
        """
        let playlists = try decode(SubsonicPlaylistsResponse.self, json).playlists

        #expect(playlists.map(\.name) == ["Evening Wind Down", "Focus, No Words"])
        #expect(playlists[0].songCount == 24)
    }

    @Test("A playlist keeps every entry, including a song repeated in it")
    func playlistPreservesDuplicateEntries() throws {
        // A playlist is an ordered list of references, and Subsonic places no
        // requirement that they be distinct — the same track added twice
        // while a playlist was being built is entirely legitimate data. The
        // decode layer must not be where a repeat quietly goes missing; the
        // view that renders these has to be the one place duplicates are
        // handled (by identifying each row by its position, not the track's
        // own id — see `CollectionDetailView.trackRows`).
        let json = """
        {"subsonic-response":{"status":"ok","playlist":{"id":"pl-1","name":"Musicals",
          "entry":[
            {"id":"tr-1","title":"Overture"},
            {"id":"tr-2","title":"Defying Gravity"},
            {"id":"tr-1","title":"Overture"}
          ]}}}
        """
        let entries = try decode(SubsonicPlaylistResponse.self, json).playlist.entry

        #expect(entries.count == 3)
        #expect(entries.map(\.id) == ["tr-1", "tr-2", "tr-1"])
    }

    @Test("A freshly created playlist decodes with no entries, not a failure")
    func decodesNewlyCreatedPlaylist() throws {
        // `createPlaylist` and `updatePlaylist`'s own envelope both reuse this
        // type. A brand-new playlist has nothing in it yet, and Navidrome
        // omits the `entry` key entirely rather than sending an empty array.
        let json = """
        {"subsonic-response":{"status":"ok","playlist":{"id":"pl-9","name":"Late Nights","songCount":0}}}
        """
        let playlist = try decode(SubsonicPlaylistResponse.self, json).playlist

        #expect(playlist.id == "pl-9")
        #expect(playlist.name == "Late Nights")
        #expect(playlist.entry.isEmpty)
    }

    /// Verbatim shapes from a real Navidrome running smart playlists, captured
    /// by asking the server directly rather than by imagining the response.
    ///
    /// The first is `Audiophile Reference` **before** anything had asked for
    /// its contents: `readonly: true`, a zero `validUntil`, and a `songCount`
    /// of 0 while the playlist actually holds 100 tracks. The second is a
    /// hand-made playlist, `readonly: false`, whose 64 is real. Both were taken
    /// from the same `getPlaylists.view` response.
    @Test("A smart playlist's zero track count is unknown, not empty")
    func smartPlaylistCountIsUnknown() throws {
        let json = """
        {"subsonic-response":{"status":"ok","playlists":{"playlist":[
          {"id":"3rei0Qp3lDgKwmbDQg4GAi","name":"Audiophile Reference",
           "comment":"24-bit, 96kHz and above","songCount":0,"duration":0,
           "owner":"admin","readonly":true,"validUntil":"0001-01-01T00:00:05Z"},
          {"id":"pl-plain","name":"Disney Singalong","comment":"Auto-imported",
           "songCount":64,"duration":12752,"owner":"admin","readonly":false}
        ]}}}
        """
        let playlists = try decode(SubsonicPlaylistsResponse.self, json).playlists

        #expect(playlists[0].readonly == true)
        #expect(playlists[0].hasUnevaluatedCount, "0 from a rules-based list means 'not run yet'")
        #expect(playlists[0].comment == "24-bit, 96kHz and above")

        #expect(playlists[1].readonly == false)
        #expect(
            !playlists[1].hasUnevaluatedCount,
            "an ordinary playlist's count is its count, even when it is small"
        )
    }

    /// The distinction that keeps the fix narrow: an ordinary playlist really
    /// can be empty, and must still say so.
    @Test("An empty hand-made playlist still reports zero")
    func emptyOrdinaryPlaylistIsKnownToBeEmpty() throws {
        let json = """
        {"subsonic-response":{"status":"ok","playlists":{"playlist":[
          {"id":"pl-new","name":"Late Nights","songCount":0,"duration":0,
           "owner":"jacob","readonly":false}
        ]}}}
        """
        let playlist = try decode(SubsonicPlaylistsResponse.self, json).playlists[0]

        #expect(!playlist.hasUnevaluatedCount)
    }

    /// A server that does not send `readonly` at all — an older Navidrome, or
    /// another Subsonic implementation — must not have every empty playlist
    /// treated as unevaluated.
    @Test("A server that omits readonly is taken at its word")
    func missingReadonlyIsNotSmart() throws {
        let json = """
        {"subsonic-response":{"status":"ok","playlists":{"playlist":[
          {"id":"pl-1","name":"Nothing Here","songCount":0}
        ]}}}
        """
        let playlist = try decode(SubsonicPlaylistsResponse.self, json).playlists[0]

        #expect(playlist.readonly == nil)
        #expect(!playlist.hasUnevaluatedCount)
    }

    @Test("Decodes favourites across all three entity types")
    func decodesStarred() throws {
        let json = """
        {"subsonic-response":{"status":"ok","starred2":{
          "artist":[{"id":"ar-2","name":"Mono Atlas"}],
          "album":[{"id":"al-1","name":"Night Drive"}],
          "song":[{"id":"tr-1","title":"Halflight"},{"id":"tr-2","title":"Low Orbit"}]}}}
        """
        let starred = try decode(SubsonicStarredResponse.self, json)

        #expect(starred.artists.count == 1)
        #expect(starred.albums.count == 1)
        #expect(starred.songs.count == 2)
    }

    @Test("No favourites at all decodes to three empty lists")
    func decodesEmptyStarred() throws {
        let json = """
        {"subsonic-response":{"status":"ok","starred2":{}}}
        """
        let starred = try decode(SubsonicStarredResponse.self, json)

        #expect(starred.artists.isEmpty)
        #expect(starred.albums.isEmpty)
        #expect(starred.songs.isEmpty)
    }

    @Test("Decodes a search across types")
    func decodesSearch() throws {
        let json = """
        {"subsonic-response":{"status":"ok","searchResult3":{
          "artist":[{"id":"ar-2","name":"Mono Atlas","albumCount":3}],
          "album":[{"id":"al-1","name":"Night Drive","artist":"Mono Atlas"}],
          "song":[{"id":"tr-1","title":"Halflight","artist":"Mono Atlas","duration":204}]}}}
        """
        let results = try decode(SubsonicSearchResponse.self, json)

        #expect(results.artists.count == 1)
        #expect(results.albums.count == 1)
        #expect(results.songs.count == 1)
    }

    @Test("A search that matched nothing decodes to empty, not an error")
    func decodesEmptySearch() throws {
        let json = """
        {"subsonic-response":{"status":"ok","searchResult3":{}}}
        """
        let results = try decode(SubsonicSearchResponse.self, json)
        #expect(results.songs.isEmpty)
    }

    @Test("Decodes a single song")
    func decodesSong() throws {
        let json = """
        {"subsonic-response":{"status":"ok","song":{"id":"tr-1","title":"Halflight",
          "artist":"Mono Atlas","album":"Night Drive","albumId":"al-1","duration":204,"coverArt":"al-1"}}}
        """
        let song = try decode(SubsonicSongResponse.self, json).song

        #expect(song.title == "Halflight")
        #expect(song.duration == 204)
        #expect(song.coverArt == "al-1")
    }

    @Test("A song with no cover of its own still knows its album")
    func songFallsBackToItsAlbumForArt() throws {
        // The fallback a track's cover depends on. `coverArt` is optional in the
        // protocol and Navidrome omits it on some playlist entries, which is how
        // a track reached CarPlay with a blank grey background: the by-id path
        // fell back to `albumId` and the by-entry path had nothing to fall back
        // to, so the same track had a cover when looked up and none when played
        // from a list.
        let json = """
        {"subsonic-response":{"status":"ok","song":{"id":"tr-2","title":"Part of Your World",
          "artist":"Jodi Benson","album":"The Little Mermaid","albumId":"al-9","duration":182}}}
        """
        let song = try decode(SubsonicSongResponse.self, json).song

        #expect(song.coverArt == nil)
        #expect(song.albumId == "al-9")
    }

    // MARK: - Errors

    @Test("A server-side error surfaces as ServerError, not a decode failure")
    func surfacesRemoteError() {
        // Without this, a wrong password while browsing would read as
        // "the response couldn't be read", pointing at the wrong problem.
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1",
          "error":{"code":40,"message":"Wrong username or password"}}}
        """
        #expect(throws: ServerError.credentialsRejected) {
            try decode(SubsonicAlbumResponse.self, json)
        }
    }

    @Test("A not-found error keeps its own code")
    func surfacesNotFound() {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1",
          "error":{"code":70,"message":"Album not found"}}}
        """
        #expect(throws: ServerError.remote(code: 70, message: "Album not found")) {
            try decode(SubsonicAlbumResponse.self, json)
        }
    }

    /// `LibraryCache` writes `MediaEntry` to disk, so every field added to it
    /// from now on has to survive a cache written by the previous version.
    ///
    /// This is the trap `DownloadPart` documents one file over: a `Codable`
    /// property with a default value is **not** optional at decode time — a
    /// missing key throws, and one throw here empties a library cache. It is
    /// safe only because `parentID` is genuinely `Optional`, which makes the
    /// synthesised decoder use `decodeIfPresent`. Asserted rather than assumed.
    @Test("An entry cached before parentID existed still decodes")
    func decodesEntryWrittenByAnOlderVersion() throws {
        let current = MediaEntry(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "al-1"),
            role: .album,
            title: "Night Drive",
            parentID: "ar-2"
        )
        // What the previous version would have written: the same entry with the
        // new key simply absent.
        var fields = try #require(
            try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(current)
            ) as? [String: Any]
        )
        #expect(fields.removeValue(forKey: "parentID") != nil, "the key must be there to remove")

        let older = try JSONSerialization.data(withJSONObject: fields)
        let decoded = try JSONDecoder().decode(MediaEntry.self, from: older)

        #expect(decoded.parentID == nil)
        #expect(decoded.title == "Night Drive")
    }

    @Test("Errors surface the same way from every response type")
    func errorsAreUniform() {
        let json = """
        {"subsonic-response":{"status":"failed","error":{"code":40,"message":"nope"}}}
        """
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicArtistsResponse.self, json) }
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicAlbumListResponse.self, json) }
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicPlaylistsResponse.self, json) }
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicSearchResponse.self, json) }
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicStarredResponse.self, json) }
        #expect(throws: ServerError.credentialsRejected) { try decode(SubsonicSongResponse.self, json) }
    }
}


@Suite("What a Subsonic server can be asked to do")
struct SubsonicVersionTests {

    /// **The bug this pins.** `authenticate()` carried a comment saying it read
    /// the envelope's `type` to tell Navidrome from anything else, and never
    /// read it — so Gonic, Ampache, Astiga, LMS and Subsonic itself all received
    /// `ServerCapabilities.navidrome()` verbatim, `supportsPlaylistEditing: true`
    /// included, on the strength of the adapter's class name.
    @Test("Playlist editing follows the protocol version, not the adapter's name")
    func playlistEditingFollowsTheVersion() {
        // `updatePlaylist` with songIdToAdd / songIndexToRemove arrived in 1.8.0.
        #expect(SubsonicVersion.supportsPlaylistEditing("1.16.1"))
        #expect(SubsonicVersion.supportsPlaylistEditing("1.8.0"))
        #expect(SubsonicVersion.supportsPlaylistEditing("2.0"))
        #expect(!SubsonicVersion.supportsPlaylistEditing("1.7.0"))
        #expect(!SubsonicVersion.supportsPlaylistEditing("1.0.0"))
    }

    /// A version that cannot be read is assumed capable. Refusing on a parse
    /// failure would remove a working feature from anyone whose server formats
    /// the field unexpectedly — a worse trade than offering an action to the
    /// few servers old enough to refuse it, which answer with a Subsonic error
    /// the app already surfaces.
    @Test("An unreadable version is not treated as an old one")
    func unreadableVersionsAreAssumedCapable() {
        #expect(SubsonicVersion.supportsPlaylistEditing(nil))
        #expect(SubsonicVersion.supportsPlaylistEditing(""))
        #expect(SubsonicVersion.supportsPlaylistEditing("beta"))
        #expect(SubsonicVersion.supportsPlaylistEditing("1"))
    }

    @Test("Capabilities carry what the server said it is")
    func capabilitiesCarryTheServerIdentity() {
        let gonic = ServerCapabilities.navidrome(
            serverType: "gonic",
            protocolVersion: "1.7.0",
            serverVersion: "0.16.4"
        )
        #expect(gonic.serverType == "gonic")
        #expect(gonic.serverVersion == "0.16.4")
        #expect(!gonic.supportsPlaylistEditing)

        let navidrome = ServerCapabilities.navidrome(
            serverType: "navidrome",
            protocolVersion: "1.16.1",
            serverVersion: "0.63.2"
        )
        #expect(navidrome.supportsPlaylistEditing)
    }
}
