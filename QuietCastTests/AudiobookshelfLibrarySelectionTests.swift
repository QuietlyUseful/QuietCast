import Foundation
import Testing
@testable import QuietCastCore

/// Two faults found by pointing the app at the public Audiobookshelf demo
/// instance the App Review notes send a reviewer to
/// (`docs/quietcast-review-notes.md`), 2026-08-29. Both are ordinary for any
/// Audiobookshelf account and neither was visible to the suite.
///
/// The demo returns four libraries in this order: **Audiobooks** (16 items),
/// **E-Books** (6, all EPUB), **Mixed** (0), **Podcasts**.
///
/// 1. `librariesByKind[library.kind] = library` in a loop is last-one-wins, so
///    "Books" became **Mixed** — empty — while sixteen audiobooks sat in a
///    library the app had silently discarded.
/// 2. An Audiobookshelf book library is not required to hold audio. An EPUB
///    arrives as an ordinary `book` item with no audio files, and QuietCast
///    listed it as a playable row.
private func library(
    _ id: String,
    _ name: String,
    kind: MediaKind = .audiobook
) -> RemoteLibrary {
    RemoteLibrary(id: id, name: name, kind: kind)
}

@Suite("Audiobookshelf library selection")
struct AudiobookshelfLibrarySelectionTests {

    /// The demo instance's exact shape, in its exact order.
    ///
    /// Fails against the unfixed code, which took the **last** book library.
    @Test("The fullest book library wins, not the last one listed")
    func picksFullestLibrary() {
        let libraries = [
            library("audiobooks", "Audiobooks"),
            library("ebooks", "E-Books"),
            library("mixed", "Mixed"),
            library("podcasts", "Podcasts", kind: .podcast)
        ]
        let counts = ["audiobooks": 16, "ebooks": 6, "mixed": 0, "podcasts": 2]

        let chosen = AudiobookshelfServer.preferredLibraries(from: libraries, counts: counts)

        #expect(chosen[.audiobook]?.id == "audiobooks")
        #expect(chosen[.podcast]?.id == "podcasts")
    }

    /// An empty library must never shadow a full one, whichever order they
    /// arrive in — the bug was order-dependent, so the reversed case has to
    /// pass too or the fix is only luck.
    @Test("An empty library never wins, in either order")
    func emptyNeverWins() {
        let forwards = AudiobookshelfServer.preferredLibraries(
            from: [library("full", "Full"), library("empty", "Empty")],
            counts: ["full": 9, "empty": 0]
        )
        let backwards = AudiobookshelfServer.preferredLibraries(
            from: [library("empty", "Empty"), library("full", "Full")],
            counts: ["empty": 0, "full": 9]
        )
        #expect(forwards[.audiobook]?.id == "full")
        #expect(backwards[.audiobook]?.id == "full")
    }

    /// A count the server would not give is not a claim of emptiness. An older
    /// server gives no counts at all, and the choice must still be stable
    /// rather than arbitrary — the first listed wins.
    @Test("Unknown counts fall back to the server's own order, not to nothing")
    func unknownCountsFallBackToOrder() {
        let none = AudiobookshelfServer.preferredLibraries(
            from: [library("first", "First"), library("second", "Second")],
            counts: [:]
        )
        #expect(none[.audiobook]?.id == "first")

        // A library that could be counted beats one that could not, because
        // the unknown one may be empty and the known one demonstrably is not.
        let partial = AudiobookshelfServer.preferredLibraries(
            from: [library("unknown", "Unknown"), library("known", "Known")],
            counts: ["known": 3]
        )
        #expect(partial[.audiobook]?.id == "known")
    }

    /// Equal counts must not flip between launches.
    @Test("A tie is broken by the server's order")
    func tiesAreStable() {
        let chosen = AudiobookshelfServer.preferredLibraries(
            from: [library("a", "A"), library("b", "B")],
            counts: ["a": 5, "b": 5]
        )
        #expect(chosen[.audiobook]?.id == "a")
    }

    /// One library of a kind is chosen whether or not it could be counted —
    /// the no-choice case must not fall through to nothing.
    @Test("A single library is chosen with no counts at all")
    func singleLibraryNeedsNoCount() {
        let chosen = AudiobookshelfServer.preferredLibraries(
            from: [library("only", "Only"), library("pods", "Pods", kind: .podcast)],
            counts: [:]
        )
        #expect(chosen[.audiobook]?.id == "only")
        #expect(chosen[.podcast]?.id == "pods")
    }
}

@Suite("Audiobookshelf playable audio")
struct AudiobookshelfPlayableAudioTests {

    /// Decoded from JSON rather than built by hand, because the fields that
    /// matter are ones Audiobookshelf omits on some item shapes and the
    /// question is precisely what happens when they are absent. A hand-built
    /// value would let the test author decide that.
    private func item(_ json: String) throws -> ABSLibraryItem {
        try JSONDecoder().decode(ABSLibraryItem.self, from: Data(json.utf8))
    }

    /// The exact shape the demo's E-Books library returns.
    @Test("An EPUB with no audio files is not playable")
    func ebookIsNotPlayable() throws {
        let ebook = try item("""
        {"id":"e1","mediaType":"book","media":{"numAudioFiles":0,"numTracks":0,"duration":0,
         "metadata":{"title":"Alice's Adventures in Wonderland"}}}
        """)
        #expect(ebook.hasPlayableAudio(kind: .audiobook) == false)
    }

    /// The exact shape the demo's Audiobooks library returns.
    @Test("An audiobook with a track is playable")
    func audiobookIsPlayable() throws {
        let book = try item("""
        {"id":"b1","mediaType":"book","media":{"numAudioFiles":1,"numTracks":1,"duration":3227.2,
         "metadata":{"title":"First Fifty Digits of Pi"}}}
        """)
        #expect(book.hasPlayableAudio(kind: .audiobook))
    }

    /// **The direction that must never be wrong.** A podcast show carries no
    /// audio of its own — the demo's shows have no `numAudioFiles`, no
    /// `numTracks` and no `duration` at all — so a rule that did not ask the
    /// kind would hide every podcast on the server.
    @Test("A podcast show is playable despite carrying none of the audio fields")
    func podcastShowIsPlayable() throws {
        let show = try item("""
        {"id":"p1","mediaType":"podcast","media":{"numEpisodes":23,
         "metadata":{"title":"Librivox Community Podcast"}}}
        """)
        #expect(show.hasPlayableAudio(kind: .podcast))
    }

    /// A field the server did not send is not a claim that there is no audio.
    /// Hiding a real audiobook because a response was minified would be a far
    /// worse fault than showing an e-book.
    @Test("Missing fields mean unknown, never unplayable")
    func absentFieldsKeepTheItem() throws {
        let sparse = try item("""
        {"id":"b2","mediaType":"book","media":{"metadata":{"title":"No counts here"}}}
        """)
        #expect(sparse.hasPlayableAudio(kind: .audiobook))

        let noMedia = try item("""
        {"id":"b3","mediaType":"book"}
        """)
        #expect(noMedia.hasPlayableAudio(kind: .audiobook))
    }

    /// An older server omits `numAudioFiles` but still says how many tracks
    /// there are. Either a track or a duration is enough to keep the item.
    @Test("Without numAudioFiles, tracks or duration keep the item")
    func fallsBackToTracksAndDuration() throws {
        let noTracksNoDuration = try item("""
        {"id":"b4","mediaType":"book","media":{"numTracks":0,"duration":0,"metadata":{"title":"E"}}}
        """)
        #expect(noTracksNoDuration.hasPlayableAudio(kind: .audiobook) == false)

        let durationOnly = try item("""
        {"id":"b5","mediaType":"book","media":{"numTracks":0,"duration":120,"metadata":{"title":"D"}}}
        """)
        #expect(durationOnly.hasPlayableAudio(kind: .audiobook))
    }

    /// The server's own verdict, for both kinds. A file that has gone cannot
    /// play, and a row that opens onto nothing is the thing being removed.
    @Test("Items the server marks missing or invalid are dropped, for either kind")
    func missingAndInvalidAreDropped() throws {
        let missing = try item("""
        {"id":"b6","mediaType":"book","isMissing":true,
         "media":{"numAudioFiles":3,"numTracks":3,"duration":90,"metadata":{"title":"Gone"}}}
        """)
        #expect(missing.hasPlayableAudio(kind: .audiobook) == false)

        let invalidShow = try item("""
        {"id":"p2","mediaType":"podcast","isInvalid":true,"media":{"numEpisodes":4}}
        """)
        #expect(invalidShow.hasPlayableAudio(kind: .podcast) == false)
    }
}
