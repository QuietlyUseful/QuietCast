import Foundation
import Testing
@testable import QuietCastCore

/// `PlaybackSpeed` stopped being an eight-case enum and became a clamped,
/// quantised value. The properties worth holding onto are the ones the enum got
/// for free and a bare `Double` would not: a bounded range, and two routes to
/// the same speed producing one value.
@Suite("Playback speed")
struct PlaybackSpeedTests {

    @Test("Anything outside the usable range is clamped, not accepted")
    func clamps() {
        #expect(PlaybackSpeed(99).rawValue == PlaybackSpeed.range.upperBound)
        #expect(PlaybackSpeed(0).rawValue == PlaybackSpeed.range.lowerBound)
        #expect(PlaybackSpeed(-4).rawValue == PlaybackSpeed.range.lowerBound)
    }

    /// A rate `AVPlayer` cannot honour stops playback outright, so nothing may
    /// construct one — including from arithmetic that has gone wrong.
    @Test("A value that is not a number becomes 1x rather than propagating")
    func rejectsNonFinite() {
        #expect(PlaybackSpeed(.nan) == .x1)
        #expect(PlaybackSpeed(.infinity) == .x1)
    }

    /// The slider and the preset button must agree. If they did not, landing on
    /// 1.5 with the slider would leave the 1.5x chip unhighlighted.
    @Test("Two routes to the same speed compare equal")
    func quantisationMakesEqualityWork() {
        #expect(PlaybackSpeed(1.5000001) == PlaybackSpeed.x15)
        #expect(PlaybackSpeed(1.4999999) == PlaybackSpeed.x15)
        #expect(PlaybackSpeed(1.52) == PlaybackSpeed.x15)
        #expect(PlaybackSpeed(1.53) == PlaybackSpeed(1.55))
    }

    /// The device's own decimal separator, whatever it is.
    ///
    /// **These assertions used to spell out "1.5x", and so passed only on an
    /// English-locale simulator.** `PlaybackSpeed.label` is deliberately
    /// locale-aware — its formatter carries a comment saying so — and it is
    /// more locale-aware than a decimal point: Arabic renders the *digits*
    /// natively too, so `x2` is "٢x" there. Pinning the separator alone was
    /// still wrong, and the Arabic run said so.
    ///
    /// So these test the properties the test names claim, not the spelling.
    private var separator: String {
        Locale.current.decimalSeparator ?? "."
    }

    @Test("Fine control reaches the speeds the preset list could not")
    func reachesBetweenPresets() {
        // The *value*, which is what "reaches" means. The label is a rendering
        // of it and belongs to the test below.
        #expect(PlaybackSpeed(1.05).rawValue == 1.05)
        #expect(PlaybackSpeed(1.1).rawValue == 1.1)
        #expect(PlaybackSpeed(1.35).rawValue == 1.35)
        #expect(!PlaybackSpeed.presets.contains(PlaybackSpeed(1.05)))
    }

    @Test("Labels do not print trailing zeros or floating-point noise")
    func labels() {
        // A whole number carries no fraction at all — not "1.00", and not
        // "1,00". The absence of a separator is the assertion, in any script.
        #expect(!PlaybackSpeed.x1.label.contains(separator))
        #expect(!PlaybackSpeed.x2.label.contains(separator))

        // 1.75 / 0.05 is not exact in binary. The bug this guards against is
        // "1.750000000000002" reaching the screen, so what matters is how many
        // digits follow the separator — two at most, whatever they look like.
        for speed in [PlaybackSpeed.x15, PlaybackSpeed(1.75), PlaybackSpeed(1.05)] {
            let label = speed.label.replacingOccurrences(of: "x", with: "")
            let fraction = label.components(separatedBy: separator).dropFirst().first ?? ""
            #expect(fraction.count <= 2, "\(speed.label) has floating-point noise in it")
            #expect(!fraction.isEmpty, "\(speed.label) lost its fractional part")
        }
    }

    /// CarPlay's one speed button. It used to look the current speed up in the
    /// preset list, which returns nothing the moment the phone's slider has
    /// been used — leaving the car's button doing nothing at all.
    @Test("The next preset is found from a speed that is not a preset")
    func nextPresetFromAnArbitrarySpeed() {
        #expect(PlaybackSpeed(1.35).nextPreset() == .x15)
        #expect(PlaybackSpeed(1.05).nextPreset() == .x11)
        #expect(PlaybackSpeed.x1.nextPreset() == .x11)
    }

    @Test("Stepping past the fastest preset wraps to the slowest")
    func nextPresetWraps() {
        #expect(PlaybackSpeed.x3.nextPreset() == PlaybackSpeed.presets[0])
        #expect(PlaybackSpeed(2.9).nextPreset() == .x3)
    }

    @Test("Adjusting by steps moves by one step and stops at the ends")
    func adjusting() {
        #expect(PlaybackSpeed.x1.adjusted(bySteps: 1) == PlaybackSpeed(1.05))
        #expect(PlaybackSpeed.x1.adjusted(bySteps: -1) == PlaybackSpeed(0.95))
        #expect(PlaybackSpeed.x3.adjusted(bySteps: 1) == .x3)
        #expect(PlaybackSpeed(PlaybackSpeed.range.lowerBound).adjusted(bySteps: -1).rawValue
                == PlaybackSpeed.range.lowerBound)
    }

    /// The enum encoded as a bare number. A synthesised struct conformance would
    /// write `{"rawValue": 1.5}` and fail to read anything an older build wrote
    /// — which for `PlaybackItem.defaultSpeed` means every item losing its
    /// per-item speed.
    @Test("Encoding stays a bare number, as the enum's did")
    func codingShape() throws {
        let data = try JSONEncoder().encode(PlaybackSpeed.x15)
        #expect(String(data: data, encoding: .utf8) == "1.5")
        #expect(try JSONDecoder().decode(PlaybackSpeed.self, from: Data("1.5".utf8)) == .x15)
    }

    @Test("A speed decoded from an out-of-range number is clamped, not trusted")
    func decodingClamps() throws {
        let decoded = try JSONDecoder().decode(PlaybackSpeed.self, from: Data("50".utf8))
        #expect(decoded.rawValue == PlaybackSpeed.range.upperBound)
    }

    @Test("Every preset is itself a valid, unchanged value")
    func presetsAreStable() {
        for preset in PlaybackSpeed.presets {
            #expect(PlaybackSpeed(preset.rawValue) == preset)
            #expect(PlaybackSpeed.range.contains(preset.rawValue))
        }
        #expect(PlaybackSpeed.presets == PlaybackSpeed.presets.sorted())
    }
}

/// What "End of …" means for what is loaded, and the fade (1.1 B1, F1).
@Suite("Sleep timer: where it stops, and the fade")
struct SleepTimerStopTests {
    private let server = UUID()

    private func item(_ kind: MediaKind, chapters: [Chapter] = []) -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: kind, remoteID: "x"),
            title: "Title",
            duration: 600,
            timeline: .single(duration: 600, source: .remote(URL(string: "https://example.test/a")!)),
            chapters: chapters
        )
    }

    private let marks = [Chapter(id: 0, title: "One", start: 0, end: 300), Chapter(id: 1, title: "Two", start: 300, end: 600)]

    /// The player stops at a chapter's end whenever there are chapters; the
    /// label said "End of episode" for a podcast that had them.
    @Test("A podcast with chapters stops at the chapter, and says so")
    func chapteredPodcast() {
        #expect(SleepTimer.stop(for: item(.podcast, chapters: marks)) == .chapter)
    }

    /// And said "End of chapter" for a book with none, which plays to its end.
    @Test("A book with no chapters stops at the end of the book, and says so")
    func unchapteredBook() {
        #expect(SleepTimer.stop(for: item(.audiobook)) == .book)
        #expect(SleepTimer.stop(for: item(.audiobook, chapters: marks)) == .chapter)
    }

    @Test("A track stops at its end; a podcast with no chapters at the episode's")
    func trackAndEpisode() {
        #expect(SleepTimer.stop(for: item(.music)) == .track)
        #expect(SleepTimer.stop(for: item(.podcast)) == .episode)
    }

    @Test("Four different names, and a countdown is the same whatever plays")
    func labels() {
        let names = [item(.music), item(.podcast), item(.audiobook), item(.audiobook, chapters: marks)]
            .map { SleepTimer.endOfEpisode.label(for: $0) }
        #expect(Set(names).count == 4)
        #expect(SleepTimer.minutes(15).label(for: item(.music)) == SleepTimer.minutes(15).label)
    }

    /// The option's name is how a listener tells where it stops, so two
    /// stops with one name is B1 again in that language. Turkish said
    /// "Bölüm sonu" for both chapter and episode: one word for both.
    @Test("The four End of names differ in every language", arguments: ["ar", "de", "en", "es", "fr", "it", "nl", "pt-BR", "tr"])
    func namesDifferInEveryLanguage(_ language: String) {
        let locale = Locale(identifier: language)
        let names = [
            CoreStrings.text("End of chapter", locale: locale),
            CoreStrings.text("End of track", locale: locale),
            CoreStrings.text("End of episode", locale: locale),
            CoreStrings.text("End of book", locale: locale)
        ]
        #expect(Set(names).count == 4, "\(language): \(names)")
    }

    @Test("A book or podcast the timer paused goes back by the fade; music and a paused item do not")
    func resumePoint() {
        #expect(SleepFade.resumePoint(stoppedAt: 600, wasPlaying: true, kind: .audiobook) == 600 - SleepFade.duration)
        #expect(SleepFade.resumePoint(stoppedAt: 600, wasPlaying: true, kind: .podcast) == 600 - SleepFade.duration)
        #expect(SleepFade.resumePoint(stoppedAt: 10, wasPlaying: true, kind: .audiobook) == 0, "not before the start")
        #expect(SleepFade.resumePoint(stoppedAt: 600, wasPlaying: true, kind: .music) == nil)
        #expect(SleepFade.resumePoint(stoppedAt: 600, wasPlaying: false, kind: .audiobook) == nil)
    }

    @Test("The fade is full outside its window, silent at the stop, and only ever falls")
    func fadeCurve() {
        #expect(SleepFade.volume(remaining: 120) == 1)
        #expect(SleepFade.volume(remaining: SleepFade.duration) == 1)
        #expect(SleepFade.volume(remaining: 0) == 0)
        #expect(SleepFade.volume(remaining: -3) == 0)
        #expect(SleepFade.volume(remaining: .infinity) == 1)
        let steps = stride(from: SleepFade.duration, through: 0, by: -0.5).map { SleepFade.volume(remaining: $0) }
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 >= $1 })
        #expect(SleepFade.volume(remaining: SleepFade.duration / 2) < 0.5, "half way through the fade should be well below half")
    }
}
