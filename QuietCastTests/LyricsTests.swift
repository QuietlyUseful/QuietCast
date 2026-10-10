import Foundation
import Testing
@testable import QuietCastCore

/// Lyrics from OpenSubsonic's `songLyrics` extension (Phase 3).
struct LyricsTests {

    private func decode(_ json: String) throws -> SubsonicLyricsResponse {
        try JSONDecoder().decode(SubsonicLyricsResponse.self, from: Data(json.utf8))
    }

    /// Verbatim from `demo.navidrome.org`, 2026-09-27: a plain set.
    @Test("A plain set decodes with no times")
    func plainSetDecodes() throws {
        let response = try decode("""
        {"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonic":true,"lyricsList":{"structuredLyrics":[
          {"displayArtist":"Nine Inch Nails","displayTitle":"Corona Radiata","lang":"eng",
           "line":[{"value":"Corona Radiata"},{"value":"Instrumental"}],"synced":false}]}}}
        """)
        let lyrics = try #require(Lyrics.best(of: response.lyrics))
        #expect(!lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["Corona Radiata", "Instrumental"])
        #expect(lyrics.currentLineIndex(at: 30) == nil, "plain text has no current line")
    }

    /// The same demo, for a song with none: an empty object, not an error.
    @Test("A song with no lyrics has nothing to show")
    func emptyListIsNil() throws {
        let response = try decode("""
        {"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonic":true,"lyricsList":{}}}
        """)
        #expect(Lyrics.best(of: response.lyrics) == nil)
    }

    /// Synced, in the spec's shape: `start` in milliseconds, and `offset`
    /// shifting every line.
    @Test("Synced lines carry their start, offset applied, and the current line follows the song")
    func syncedSetFollowsTime() throws {
        let response = try decode("""
        {"subsonic-response":{"status":"ok","version":"1.16.1","lyricsList":{"structuredLyrics":[
          {"synced":false,"line":[{"value":"plain copy"}]},
          {"synced":true,"offset":-500,"line":[
            {"start":1000,"value":"First"},{"start":5000,"value":"Second"},{"start":9000,"value":"Third"}]}]}}}
        """)
        let lyrics = try #require(Lyrics.best(of: response.lyrics))
        #expect(lyrics.isSynced, "a synced set is preferred over a plain one")
        #expect(lyrics.lines.map(\.start) == [0.5, 4.5, 8.5])
        #expect(lyrics.currentLineIndex(at: 0.2) == nil)
        #expect(lyrics.currentLineIndex(at: 4.5) == 1)
        #expect(lyrics.currentLineIndex(at: 60) == 2)
    }

    @Test("A server's refusal is an error, not an empty set")
    func failureThrows() {
        #expect(throws: (any Error).self) {
            try decode("""
            {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Song not found"}}}
            """)
        }
    }
}
