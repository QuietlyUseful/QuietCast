import Testing
import Foundation
@testable import QuietCastCore

@Suite("Volume levelling and the shake (1.3 F5, F8)")
struct VolumeLevellingTests {

    private func track(_ gain: ReplayGain?, kind: MediaKind = .music) -> PlaybackItem {
        var item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: kind, remoteID: "t"),
            title: "Halflight",
            duration: 200,
            timeline: .single(duration: 200, source: .remote(URL(string: "https://example.test/a.mp3")!))
        )
        item.replayGain = gain
        return item
    }

    @Test("An album played in order uses the album's gain; anything mixed uses the track's")
    func choosesByWhatIsPlaying() {
        let gain = ReplayGain(trackGain: -4, albumGain: -8)
        #expect(VolumeLevelling.gain(gain, wholeAlbum: true) == -8)
        #expect(VolumeLevelling.gain(gain, wholeAlbum: false) == -4)
    }

    @Test("Whichever gain the file has is used when the other is missing")
    func fallsBackToTheOtherGain() {
        #expect(VolumeLevelling.gain(ReplayGain(trackGain: -4), wholeAlbum: true) == -4)
        #expect(VolumeLevelling.gain(ReplayGain(albumGain: -8), wholeAlbum: false) == -8)
        #expect(VolumeLevelling.gain(nil, wholeAlbum: false) == nil)
    }

    @Test("Six decibels down is half the volume")
    func decibelsBecomeVolume() {
        let volume = VolumeLevelling.volume(for: track(ReplayGain(trackGain: -6)), mode: .automatic, wholeAlbum: false)
        #expect(abs(volume - 0.501) < 0.001)
    }

    @Test("A quiet track is never raised, because the player has no louder than full")
    func neverBoosts() {
        #expect(VolumeLevelling.volume(for: track(ReplayGain(trackGain: 5)), mode: .automatic, wholeAlbum: false) == 1)
    }

    @Test("A tag asking for silence is held at the floor")
    func badTagsAreBounded() {
        let volume = VolumeLevelling.volume(for: track(ReplayGain(trackGain: -60)), mode: .automatic, wholeAlbum: false)
        #expect(abs(Double(volume) - pow(10, VolumeLevelling.floor / 20)) < 0.001)
    }

    @Test("Books and podcasts are left alone, and so is everything with levelling off")
    func onlyMusicAndOnlyWhenOn() {
        let gain = ReplayGain(trackGain: -6)
        #expect(VolumeLevelling.volume(for: track(gain, kind: .audiobook), mode: .automatic, wholeAlbum: false) == 1)
        #expect(VolumeLevelling.volume(for: track(gain, kind: .podcast), mode: .automatic, wholeAlbum: false) == 1)
        #expect(VolumeLevelling.volume(for: track(gain), mode: .off, wholeAlbum: false) == 1)
        #expect(VolumeLevelling.volume(for: nil, mode: .automatic, wholeAlbum: false) == 1)
    }

    // MARK: - What Navidrome sends

    private func song(_ replayGain: String?) throws -> SubsonicSong {
        let gain = replayGain.map { #", "replayGain": \#($0)"# } ?? ""
        let json = #"{"id": "s1", "title": "Halflight"\#(gain)}"#
        return try JSONDecoder().decode(SubsonicSong.self, from: Data(json.utf8))
    }

    @Test("A tagged song's gains are read")
    func readsGains() throws {
        let loudness = try song(#"{"trackGain": -7.25, "albumGain": -6.5, "trackPeak": 0.98, "albumPeak": 1}"#).loudness
        #expect(loudness == ReplayGain(trackGain: -7.25, albumGain: -6.5))
    }

    @Test("Navidrome's zeros for an untagged file are 'not said', not a gain of nought")
    func zerosAreNotSaid() throws {
        #expect(try song(#"{"trackGain": 0, "albumGain": 0, "trackPeak": 1, "albumPeak": 1}"#).loudness == nil)
        let trackOnly = try song(#"{"trackGain": -5, "albumGain": 0}"#).loudness
        #expect(VolumeLevelling.gain(trackOnly, wholeAlbum: true) == -5, "an album asked for, and the track's own tag ignored")
    }

    @Test("A plain Subsonic server, which sends nothing, still decodes")
    func absentIsFine() throws {
        #expect(try song(nil).loudness == nil)
        #expect(try song("{}").loudness == nil)
    }

    @Test("A download keeps the gain, and one written before it was captured still opens")
    func manifestCarriesGain() throws {
        var manifest = DownloadManifest(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "t"),
            title: "Halflight",
            parts: [],
            quality: .original
        )
        manifest.replayGain = ReplayGain(trackGain: -7)
        let data = try JSONEncoder().encode(manifest)
        #expect(try JSONDecoder().decode(DownloadManifest.self, from: data).replayGain == ReplayGain(trackGain: -7))

        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["replayGain"] = nil
        let reopened = try JSONDecoder().decode(DownloadManifest.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(reopened.replayGain == nil)
    }

    // MARK: - The shake

    /// Feeds jolts of `strength` g at the given times, with the phone at
    /// rest (1 g) in between, and says whether any reading was a shake.
    private func shaken(_ recogniser: inout ShakeRecogniser, at times: [TimeInterval], strength: Double = 3) -> Bool {
        var found = false
        for time in times {
            found = recogniser.feed(x: 0, y: 0, z: 1, at: time - 0.05) || found
            found = recogniser.feed(x: strength, y: 0, z: 0, at: time) || found
        }
        return found
    }

    @Test("Three hard jolts inside a second are a shake")
    func recognisesAShake() {
        var recogniser = ShakeRecogniser()
        #expect(shaken(&recogniser, at: [0.0, 0.25, 0.5]))
    }

    @Test("Walking is not a shake: its jolts are too gentle")
    func walkingIsNotAShake() {
        var recogniser = ShakeRecogniser()
        let steps = stride(from: 0.0, to: 30, by: 0.5).map { $0 }
        #expect(!shaken(&recogniser, at: steps, strength: 1.6))
    }

    @Test("Picking the phone up, one knock, is not a shake, and neither are knocks spread out")
    func oneKnockIsNotAShake() {
        var recogniser = ShakeRecogniser()
        #expect(!shaken(&recogniser, at: [0.0]))
        #expect(!shaken(&recogniser, at: [2.0, 3.5, 5.0]))
    }

    @Test("One long shake is one shake")
    func oneShakeAtATime() {
        var recogniser = ShakeRecogniser()
        let times = stride(from: 0.0, to: 1.8, by: 0.15).map { $0 }
        var count = 0
        for time in times where recogniser.feed(x: 3, y: 0, z: 0, at: time) { count += 1 }
        #expect(count == 1)
        #expect(shaken(&recogniser, at: [4.0, 4.2, 4.4]), "never recognised a second shake after resting")
    }

    @Test("Two readings of one jolt are counted once")
    func readingsOfOneJoltCountOnce() {
        var recogniser = ShakeRecogniser()
        var found = false
        for time in [0.0, 0.01, 0.02, 0.03] { found = recogniser.feed(x: 3, y: 0, z: 0, at: time) || found }
        #expect(!found)
    }
}
