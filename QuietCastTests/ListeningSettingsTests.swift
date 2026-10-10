import Testing
import Foundation
@testable import QuietCastCore

@Suite("Listening settings")
@MainActor
struct ListeningSettingsTests {

    /// A fresh `UserDefaults` per test. The shared suite would carry state
    /// between them and, worse, between a test run and the developer's own
    /// simulator.
    private func defaults(_ name: String = UUID().uuidString) -> UserDefaults {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("Defaults when nothing has been stored")
    func defaultsWhenEmpty() {
        let settings = ListeningSettings(defaults: defaults())
        #expect(settings.skipForwardSeconds == 30)
        #expect(settings.skipBackSeconds == 15)
        #expect(settings.defaultSpeed == .x1)
    }

    /// The bug this guards: `UserDefaults.double(forKey:)` returns 0 for a key
    /// that was never written, so reading it directly would have made every
    /// fresh install a zero-second skip button rather than the intended 30.
    @Test("A missing key is not read as zero")
    func missingKeyIsNotZero() {
        let store = defaults()
        store.removeObject(forKey: "quietcast.skipForwardSeconds")
        let settings = ListeningSettings(defaults: store)
        #expect(settings.skipForwardSeconds == 30)
    }

    @Test("Values survive a reload")
    func persists() {
        let name = UUID().uuidString
        let store = defaults(name)

        let first = ListeningSettings(defaults: store)
        first.skipForwardSeconds = 45
        first.skipBackSeconds = 10
        first.defaultSpeed = .x15

        let second = ListeningSettings(defaults: store)
        #expect(second.skipForwardSeconds == 45)
        #expect(second.skipBackSeconds == 10)
        #expect(second.defaultSpeed == .x15)
    }

    @Test("Out-of-range values are clamped rather than stored")
    func clamps() {
        let settings = ListeningSettings(defaults: defaults())
        settings.skipForwardSeconds = 6_000
        #expect(settings.skipForwardSeconds == ListeningSettings.forwardRange.upperBound)
        settings.skipBackSeconds = -12
        #expect(settings.skipBackSeconds == ListeningSettings.backRange.lowerBound)
    }

    /// A stored value from an older build, or a hand-edited plist, must not
    /// produce a transport button that moves by an hour.
    @Test("A stored value outside the range is clamped on load")
    func clampsOnLoad() {
        let store = defaults()
        store.set(9_999.0, forKey: "quietcast.skipForwardSeconds")
        store.set(0.0, forKey: "quietcast.skipBackSeconds")

        let settings = ListeningSettings(defaults: store)
        #expect(settings.skipForwardSeconds == ListeningSettings.forwardRange.upperBound)
        #expect(settings.skipBackSeconds == ListeningSettings.backRange.lowerBound)
    }

    /// This used to assert that 1.37 fell back to 1×, because the speed was one
    /// of eight fixed cases and anything else was meaningless. It is meaningful
    /// now: the value is kept, quantised to the nearest step.
    @Test("A stored speed between the presets is kept, not discarded")
    func storedSpeedBetweenPresetsIsKept() {
        let store = defaults()
        store.set(1.37, forKey: "quietcast.defaultSpeed")
        #expect(ListeningSettings(defaults: store).defaultSpeed == PlaybackSpeed(1.35))
    }

    /// Clamping still has to happen, and it is the whole reason the value is a
    /// type rather than a `Double`: a stored 12× would ask `AVPlayer` for a rate
    /// it cannot honour and playback would simply stop.
    @Test("A stored speed outside the usable range is clamped on load")
    func storedSpeedIsClamped() {
        let store = defaults()
        store.set(12.0, forKey: "quietcast.defaultSpeed")
        #expect(ListeningSettings(defaults: store).defaultSpeed == PlaybackSpeed(PlaybackSpeed.range.upperBound))

        store.set(0.01, forKey: "quietcast.defaultSpeed")
        #expect(ListeningSettings(defaults: store).defaultSpeed == PlaybackSpeed(PlaybackSpeed.range.lowerBound))
    }

    /// Every speed the previous build could store is still exactly itself, so
    /// nobody's setting moves under them on upgrade.
    @Test("Every speed the old enum could store survives the change unchanged")
    func oldPresetsRoundTrip() {
        for raw in [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0] {
            let store = defaults()
            store.set(raw, forKey: "quietcast.defaultSpeed")
            #expect(ListeningSettings(defaults: store).defaultSpeed.rawValue == raw)
        }
    }

    @Test("Symbols exist for the intervals the stepper can reach, and fall back otherwise")
    func symbols() {
        #expect(ListeningSettings.forwardSymbol(30) == "goforward.30")
        #expect(ListeningSettings.backSymbol(15) == "gobackward.15")
        // 20 is reachable by the 5-second stepper but has no SF Symbol.
        #expect(ListeningSettings.forwardSymbol(20) == "goforward")
        #expect(ListeningSettings.backSymbol(20) == "gobackward")
    }
}
