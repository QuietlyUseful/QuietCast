import Foundation
import Testing
@testable import QuietCastCore

/// The splash screen's timing, which is the only part of a splash screen that
/// can be wrong in a way anybody notices.
@Suite("Splash gate")
struct SplashGateTests {

    @Test("A launch whose work finishes instantly still serves the floor")
    func fastLaunchServesTheFloor() {
        // The failure this prevents: on a warm launch with a server on the same
        // Wi-Fi, bootstrap can land in under a tenth of a second, and a logo
        // dismissed that fast is a flicker rather than a transition.
        let remaining = SplashGate.secondsRemaining(shownFor: 0, workHasFinished: true)
        #expect(remaining == SplashGate.minimumOnScreen)
    }

    @Test("Work that finishes after the floor dismisses immediately")
    func slowerWorkDoesNotPayTheFloorTwice() {
        let remaining = SplashGate.secondsRemaining(shownFor: 0.9, workHasFinished: true)
        #expect(remaining == 0, "the floor is a minimum, not an addition")
    }

    /// The one that matters. `bootstrap()` ends in `connectAll()`, and a server
    /// that is switched off does not refuse — it times out, tens of seconds
    /// later. Waiting for that would hold a usable app behind a logo.
    @Test("An unreachable server is given up on at the ceiling")
    func unfinishedWorkIsBounded() {
        let remaining = SplashGate.secondsRemaining(shownFor: 0.2, workHasFinished: false)
        #expect(remaining == SplashGate.maximumOnScreen - 0.2)
        #expect(0.2 + remaining == SplashGate.maximumOnScreen, "never past the ceiling")
    }

    @Test("Past the ceiling, the wait is over rather than negative")
    func neverNegative() {
        // Passed straight to `Task.sleep`, where a negative would be a
        // programming error rather than an instant return.
        for elapsed in [SplashGate.maximumOnScreen, 5, 60] as [TimeInterval] {
            #expect(SplashGate.secondsRemaining(shownFor: elapsed, workHasFinished: false) == 0)
            #expect(SplashGate.secondsRemaining(shownFor: elapsed, workHasFinished: true) == 0)
        }
    }

    @Test("The splash can never add more than the ceiling to a launch")
    func totalIsBounded() {
        for elapsed in stride(from: 0.0, through: 3.0, by: 0.1) {
            for finished in [true, false] {
                let total = elapsed + SplashGate.secondsRemaining(
                    shownFor: elapsed,
                    workHasFinished: finished
                )
                #expect(total <= max(elapsed, SplashGate.maximumOnScreen) + 0.000_001)
            }
        }
    }

    /// The floor being the smaller of the two is what lets `secondsRemaining`
    /// answer with one comparison. If someone raised the floor above the
    /// ceiling, a launch that had already given up on the network would start
    /// waiting *longer* than one that succeeded.
    @Test("The floor is below the ceiling")
    func boundsAreOrdered() {
        #expect(SplashGate.minimumOnScreen < SplashGate.maximumOnScreen)
        #expect(SplashGate.minimumOnScreen > 0)
    }

    /// Finishing the work must never make the wait longer than not finishing it.
    @Test("Readiness never delays the dismissal")
    func readinessNeverCostsTime() {
        for elapsed in stride(from: 0.0, through: 3.0, by: 0.05) {
            let ready = SplashGate.secondsRemaining(shownFor: elapsed, workHasFinished: true)
            let waiting = SplashGate.secondsRemaining(shownFor: elapsed, workHasFinished: false)
            #expect(ready <= waiting)
        }
    }
}
