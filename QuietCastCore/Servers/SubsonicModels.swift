import Foundation

/// Decodes a field that is an array, a single object, or absent.
///
/// The Subsonic JSON mapping is generated from XML, and implementations disagree
/// about what a one-element list looks like: some emit `"album": [{…}]`, some
/// emit `"album": {…}`. Navidrome is consistent about arrays today, but the
/// protocol does not require it and other Subsonic servers are not, so decoding
/// tolerates both rather than throwing on a library that happens to hold exactly
/// one album.
@propertyWrapper
public struct SubsonicList<Element: Decodable & Sendable>: Decodable, Sendable {
    public var wrappedValue: [Element]

    public init(wrappedValue: [Element] = []) {
        self.wrappedValue = wrappedValue
    }

    /// **One element at a time** (pre-submission hardening HS5). Decoding
    /// the array whole meant one element the model could not read (a float
    /// duration, a missing title, a numeric id) failed the array, and the
    /// fallbacks then produced an empty list with nothing said: an album of
    /// twelve tracks showed none, and a page of albums with one odd album
    /// ended the library there. An element that cannot be read is skipped,
    /// and counted in the log.
    public init(from decoder: Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            var elements: [Element] = []
            var skipped = 0
            while !array.isAtEnd {
                if let element = try? array.decode(Element.self) {
                    elements.append(element)
                } else {
                    // A failed decode does not move the container on; this does.
                    _ = try? array.decode(Skipped.self)
                    skipped += 1
                }
            }
            if skipped > 0 {
                ServerLog.library.error(
                    "Skipped \(skipped, privacy: .public) unreadable \(String(describing: Element.self), privacy: .public) element(s)"
                )
            }
            wrappedValue = elements
        } else if let single = try? decoder.singleValueContainer().decode(Element.self) {
            wrappedValue = [single]
        } else {
            wrappedValue = []
        }
    }

    /// Anything at all, read only to step past it.
    private struct Skipped: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

public extension KeyedDecodingContainer {
    /// Makes an absent list decode to empty rather than throwing.
    func decode<Element>(
        _ type: SubsonicList<Element>.Type,
        forKey key: Key
    ) throws -> SubsonicList<Element> {
        try decodeIfPresent(type, forKey: key) ?? SubsonicList<Element>()
    }
}

// MARK: - Entities

public struct SubsonicArtist: Decodable, Sendable {
    public let id: String
    public let name: String
    public let albumCount: Int?
    public let coverArt: String?
    /// Present (as a timestamp) when starred; absent when not.
    public let starred: String?

    public var isFavourite: Bool { starred != nil }
}

public struct SubsonicAlbum: Decodable, Sendable {
    public let id: String
    public let name: String
    public let artist: String?
    public let artistId: String?
    public let coverArt: String?
    public let songCount: Int?
    public let duration: Int?
    public let year: Int?
    public let genre: String?
    public let starred: String?
    @SubsonicList public var song: [SubsonicSong]

    public var isFavourite: Bool { starred != nil }
}

/// OpenSubsonic's `replayGain` on a song. Every field is optional there.
public struct SubsonicReplayGain: Decodable, Sendable {
    public let trackGain: Double?
    public let albumGain: Double?
}

public struct SubsonicSong: Decodable, Sendable {
    public let id: String
    public let title: String
    public let album: String?
    public let albumId: String?
    /// Every credited performer, which on a collaboration can be a long list.
    public let artist: String?
    public let artistId: String?
    /// The primary credit. Navidrome sets this even when `artist` lists a dozen
    /// featured performers, so it is what a player should show.
    public let albumArtist: String?
    public let coverArt: String?
    public let duration: Int?
    public let track: Int?
    public let discNumber: Int?
    public let year: Int?
    public let size: Int?
    public let suffix: String?
    public let contentType: String?
    public let bitRate: Int?
    /// OpenSubsonic. Navidrome sets all three on every song — confirmed against
    /// the public demo (0.63.2, `openSubsonic: true`) on 2026-08-23 — and a
    /// plain Subsonic server omits them, which is why they are optional.
    ///
    /// **`bitDepth` does not tell lossy from lossless.** A lossy 257 kbps AAC
    /// `.m4a` on that same server reports `bitDepth: 16`, and every MP3 reports
    /// `0`. See `AudioQuality.tier` for what actually decides it.
    public let samplingRate: Int?
    public let bitDepth: Int?
    public let channelCount: Int?
    public let starred: String?
    /// OpenSubsonic. Absent from a plain Subsonic server, and from a file
    /// with no ReplayGain tags.
    public let replayGain: SubsonicReplayGain?

    public var isFavourite: Bool { starred != nil }

    /// What volume levelling reads, or nil when the server said nothing.
    ///
    /// **Navidrome sends `0` for a gain the file has no tag for**, not an
    /// absent field: every song on its public demo carries
    /// `{trackGain: 0, albumGain: 0, trackPeak: 1, albumPeak: 1}` (0.64.2,
    /// asked 2026-11-14). So a zero is "not said". Taken as a number it would
    /// stand in for the real one beside it, and a file tagged for its track
    /// only would play unlevelled whenever its album was asked for.
    public var loudness: ReplayGain? {
        func said(_ value: Double?) -> Double? { value == 0 ? nil : value }
        return ReplayGain(trackGain: said(replayGain?.trackGain), albumGain: said(replayGain?.albumGain)).meaningful
    }

    /// What the file is, for the badge that separates a good rip from a bad one.
    public var quality: AudioQuality? {
        let quality = AudioQuality(
            format: suffix,
            contentType: contentType,
            bitRateKbps: bitRate,
            sampleRateHz: samplingRate,
            bitDepth: bitDepth,
            channelCount: channelCount
        )
        return quality.isEmpty ? nil : quality
    }

    /// What to show under a track title.
    ///
    /// Prefers the primary credit over the full performer list: "Mono Atlas"
    /// reads as metadata, "Mono Atlas feat. A, B, C & D" reads as noise in a
    /// single-line row.
    public var displayArtist: String? {
        albumArtist ?? artist
    }
}

public struct SubsonicPlaylist: Decodable, Sendable {
    public let id: String
    public let name: String
    public let songCount: Int?
    public let duration: Int?
    public let owner: String?
    public let coverArt: String?
    /// The server will not accept edits. Navidrome sets it on **smart
    /// playlists** — the `.nsp` rule files it imports from a `SmartPlaylists`
    /// folder, whose contents are a query rather than a list — and on playlists
    /// owned by another user. Measured against a real library: every one of the
    /// 18 smart playlists reported `readonly: true` and every one of the 6
    /// hand-made ones reported `false`.
    public let readonly: Bool?
    /// Navidrome carries the `.nsp` file's description here, which is the one
    /// useful thing to show in a row whose track count is not yet known.
    public let comment: String?
    @SubsonicList public var entry: [SubsonicSong]

    /// Whether `songCount` and `duration` mean anything yet.
    ///
    /// **A smart playlist is evaluated on demand.** Until something calls
    /// `getPlaylist.view` for it, Navidrome answers `getPlaylists.view` with
    /// `songCount: 0`, `duration: 0` and a zero `validUntil`; afterwards it
    /// serves the real figures until that cache expires. Proven by asking the
    /// same server twice — 15 playlists reported 0 on the first pass and their
    /// true counts (100, 150, 92, 200…) on the second, with nothing changed
    /// between but the detail fetch itself.
    ///
    /// An ordinary playlist reporting zero really is empty, so this is
    /// deliberately narrow: unknown only when the server has told us both that
    /// it is a rules-based list *and* that it has not run the rules.
    public var hasUnevaluatedCount: Bool {
        readonly == true && (songCount ?? 0) == 0
    }
}

// MARK: - Responses

/// Shared plumbing for the `{"subsonic-response": {…}}` envelope.
///
/// Each response type declares the one key it cares about; this handles reaching
/// into the envelope and surfacing a server-side error as a thrown `ServerError`
/// rather than a confusing decode failure two levels down.
private enum SubsonicRootKeys: String, CodingKey {
    case response = "subsonic-response"
}

private enum SubsonicStatusKeys: String, CodingKey {
    case status
    case error
}

private func subsonicBody(
    from decoder: Decoder
) throws -> KeyedDecodingContainer<SubsonicPayloadKeys> {
    let root = try decoder.container(keyedBy: SubsonicRootKeys.self)
    let status = try root.nestedContainer(keyedBy: SubsonicStatusKeys.self, forKey: .response)

    if try status.decodeIfPresent(String.self, forKey: .status) == "failed" {
        let error = try status.decodeIfPresent(SubsonicRemoteError.self, forKey: .error)
        throw error?.serverError ?? ServerError.remote(code: -1, message: "The server rejected the request.")
    }

    return try root.nestedContainer(keyedBy: SubsonicPayloadKeys.self, forKey: .response)
}

public enum SubsonicPayloadKeys: String, CodingKey {
    case lyricsList
    case artists
    case artist
    case album
    case albumList2
    case genres
    case starred2
    case playlists
    case playlist
    case searchResult3
    case topSongs
    case artistInfo2
    case randomSongs
    case similarSongs2
    case directory
    case index
    case song
    case entry
}

/// `getArtists` — artists grouped into alphabetical index buckets.
public struct SubsonicArtistsResponse: Decodable, Sendable {
    public let artists: [SubsonicArtist]

    private struct Container: Decodable {
        @SubsonicList var index: [Index]

        struct Index: Decodable {
            @SubsonicList var artist: [SubsonicArtist]
        }
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        let container = try body.decodeIfPresent(Container.self, forKey: .artists)
        artists = container?.index.flatMap(\.artist) ?? []
    }
}

/// `getArtist` — one artist and their albums.
public struct SubsonicArtistResponse: Decodable, Sendable {
    public let artist: SubsonicArtistDetail

    public struct SubsonicArtistDetail: Decodable, Sendable {
        public let id: String
        public let name: String
        public let coverArt: String?
        @SubsonicList public var album: [SubsonicAlbum]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        artist = try body.decode(SubsonicArtistDetail.self, forKey: .artist)
    }
}

/// `getAlbum` — one album and its tracks.
public struct SubsonicAlbumResponse: Decodable, Sendable {
    public let album: SubsonicAlbum

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        album = try body.decode(SubsonicAlbum.self, forKey: .album)
    }
}

/// `getAlbumList2` — paged album lists by type (newest, frequent, recent…).
public struct SubsonicAlbumListResponse: Decodable, Sendable {
    public let albums: [SubsonicAlbum]

    private struct Container: Decodable {
        @SubsonicList var album: [SubsonicAlbum]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        albums = try body.decodeIfPresent(Container.self, forKey: .albumList2)?.album ?? []
    }
}

/// `getGenres`: every genre the library's tags name, with how much of each.
public struct SubsonicGenresResponse: Decodable, Sendable {
    public struct Genre: Decodable, Sendable {
        /// The genre's name, which is also all there is to ask for it by.
        public let value: String
        public let songCount: Int?
        public let albumCount: Int?
    }

    public let genres: [Genre]

    private struct Container: Decodable {
        @SubsonicList var genre: [Genre]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        genres = try body.decodeIfPresent(Container.self, forKey: .genres)?.genre ?? []
    }
}

/// `getStarred2` — favourites across all three entity types.
public struct SubsonicStarredResponse: Decodable, Sendable {
    public let artists: [SubsonicArtist]
    public let albums: [SubsonicAlbum]
    public let songs: [SubsonicSong]

    private struct Container: Decodable {
        @SubsonicList var artist: [SubsonicArtist]
        @SubsonicList var album: [SubsonicAlbum]
        @SubsonicList var song: [SubsonicSong]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        let container = try body.decodeIfPresent(Container.self, forKey: .starred2)
        artists = container?.artist ?? []
        albums = container?.album ?? []
        songs = container?.song ?? []
    }
}

/// `getPlaylists`.
public struct SubsonicPlaylistsResponse: Decodable, Sendable {
    public let playlists: [SubsonicPlaylist]

    private struct Container: Decodable {
        @SubsonicList var playlist: [SubsonicPlaylist]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        playlists = try body.decodeIfPresent(Container.self, forKey: .playlists)?.playlist ?? []
    }
}

/// `getPlaylist` — one playlist and its entries.
public struct SubsonicPlaylistResponse: Decodable, Sendable {
    public let playlist: SubsonicPlaylist

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        playlist = try body.decode(SubsonicPlaylist.self, forKey: .playlist)
    }
}

/// `getRandomSongs` and `getSimilarSongs2` — a list of songs under one key.
public struct SubsonicSongListResponse: Decodable, Sendable {
    public let songs: [SubsonicSong]

    private struct Container: Decodable {
        @SubsonicList var song: [SubsonicSong]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        let container = try body.decodeIfPresent(Container.self, forKey: .randomSongs)
            ?? body.decodeIfPresent(Container.self, forKey: .similarSongs2)
        songs = container?.song ?? []
    }
}

/// `getTopSongs` — an artist's best-known songs, by name. Navidrome answers
/// an empty list without an agent (Last.fm) to rank them.
public struct SubsonicTopSongsResponse: Decodable, Sendable {
    public let songs: [SubsonicSong]

    private struct Container: Decodable {
        @SubsonicList var song: [SubsonicSong]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        songs = try body.decodeIfPresent(Container.self, forKey: .topSongs)?.song ?? []
    }
}

/// `getArtistInfo2`: read for the artists like this one **that are in the
/// library**, which is all the server lists unless asked otherwise. Its
/// biography and picture addresses are left: the picture is already the
/// artist's own `coverArt`, served by the listener's server.
public struct SubsonicArtistInfoResponse: Decodable, Sendable {
    public let similar: [SubsonicArtist]

    private struct Container: Decodable {
        @SubsonicList var similarArtist: [SubsonicArtist]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        similar = try body.decodeIfPresent(Container.self, forKey: .artistInfo2)?.similarArtist ?? []
    }
}

/// `getSong` — one track. An OpenSubsonic addition that Navidrome implements.
public struct SubsonicSongResponse: Decodable, Sendable {
    public let song: SubsonicSong

    private enum Keys: String, CodingKey {
        case song
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: SubsonicRootKeys.self)
        let status = try root.nestedContainer(keyedBy: SubsonicStatusKeys.self, forKey: .response)
        if try status.decodeIfPresent(String.self, forKey: .status) == "failed" {
            let error = try status.decodeIfPresent(SubsonicRemoteError.self, forKey: .error)
            throw error?.serverError ?? ServerError.remote(code: -1, message: "The server rejected the request.")
        }
        let body = try root.nestedContainer(keyedBy: Keys.self, forKey: .response)
        song = try body.decode(SubsonicSong.self, forKey: .song)
    }
}

/// `search3`.
public struct SubsonicSearchResponse: Decodable, Sendable {
    public let artists: [SubsonicArtist]
    public let albums: [SubsonicAlbum]
    public let songs: [SubsonicSong]

    private struct Container: Decodable {
        @SubsonicList var artist: [SubsonicArtist]
        @SubsonicList var album: [SubsonicAlbum]
        @SubsonicList var song: [SubsonicSong]
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        let container = try body.decodeIfPresent(Container.self, forKey: .searchResult3)
        artists = container?.artist ?? []
        albums = container?.album ?? []
        songs = container?.song ?? []
    }
}


/// `getLyricsBySongId`, OpenSubsonic's `songLyrics` extension.
///
/// Shape read from a real Navidrome 0.64 (`demo.navidrome.org`, 2026-09-27): a
/// song with no lyrics answers `"lyricsList": {}`, and one with them answers
/// `structuredLyrics`, each set carrying `synced` and `line` entries of
/// `value`, plus `start` in milliseconds when synced. `offset`, also in
/// milliseconds, shifts every line and is applied here.
public struct SubsonicLyricsResponse: Decodable, Sendable {
    public let lyrics: [Lyrics]

    private struct List: Decodable {
        let structuredLyrics: [Structured]?
    }

    private struct Structured: Decodable {
        let synced: Bool?
        let offset: Double?
        let line: [Line]?
    }

    private struct Line: Decodable {
        let start: Double?
        let value: String?
    }

    public init(from decoder: Decoder) throws {
        let body = try subsonicBody(from: decoder)
        let list = try body.decodeIfPresent(List.self, forKey: .lyricsList)
        lyrics = (list?.structuredLyrics ?? []).map { set in
            let synced = set.synced ?? false
            let offset = (set.offset ?? 0) / 1_000
            let lines = (set.line ?? []).map { line in
                Lyrics.Line(
                    start: synced ? line.start.map { $0 / 1_000 + offset } : nil,
                    text: line.value ?? ""
                )
            }
            return Lyrics(lines: lines, isSynced: synced && lines.contains { $0.start != nil })
        }
    }
}
