import Foundation
import Testing
@testable import QuietCastCore

@Suite("Media identity")
struct MediaIdentityTests {
    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    @Test("Round-trips through its string form")
    func roundTrip() {
        let id = MediaID(serverID: server, kind: .music, remoteID: "tr-1234")
        let decoded = MediaID(id.description)
        #expect(decoded == id)
    }

    @Test("Round-trips a podcast episode's two-part identity")
    func roundTripWithSubID() {
        let id = MediaID(serverID: server, kind: .podcast, remoteID: "li_abc", subID: "ep_xyz")
        #expect(MediaID(id.description) == id)
    }

    @Test("A nil subID stays distinguishable from an empty one")
    func nilVersusEmptySubID() {
        let none = MediaID(serverID: server, kind: .audiobook, remoteID: "book")
        let empty = MediaID(serverID: server, kind: .audiobook, remoteID: "book", subID: "")

        #expect(none != empty)
        #expect(MediaID(none.description) == none)
        #expect(MediaID(empty.description) == empty)
        #expect(MediaID(none.description)?.subID == nil)
        #expect(MediaID(empty.description)?.subID == "")
    }

    @Test("Survives separators and escapes inside a server's own IDs")
    func escapesSeparators() {
        // We do not own the ID format, so it may contain anything.
        let awkward = ["a|b", "back\\slash", "both\\|mixed", "|", "\\", "||\\\\"]
        for remoteID in awkward {
            let id = MediaID(serverID: server, kind: .music, remoteID: remoteID, subID: remoteID)
            #expect(MediaID(id.description) == id, "Failed to round-trip \(remoteID)")
        }
    }

    @Test("Rejects strings that are not valid identities")
    func rejectsMalformed() {
        #expect(MediaID("") == nil)
        #expect(MediaID("not-a-uuid|music|x|0") == nil)
        #expect(MediaID("\(server.uuidString)|karaoke|x|0") == nil)
        #expect(MediaID("\(server.uuidString)|music|x") == nil)
        #expect(MediaID("\(server.uuidString)|music|x|9") == nil)
    }

    @Test("The same remote ID on two servers is two different things")
    func serverScopesIdentity() {
        let other = UUID()
        let first = MediaID(serverID: server, kind: .music, remoteID: "1")
        let second = MediaID(serverID: other, kind: .music, remoteID: "1")
        #expect(first != second)
    }

    @Test("Kind carries the resume and transport rules")
    func kindSemantics() {
        #expect(!MediaKind.music.resumesPosition)
        #expect(MediaKind.audiobook.resumesPosition)
        #expect(MediaKind.podcast.resumesPosition)

        #expect(!MediaKind.music.isSpokenWord)
        #expect(MediaKind.audiobook.isSpokenWord)
        #expect(MediaKind.podcast.isSpokenWord)
    }
}
