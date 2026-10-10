import Foundation
import Testing
@testable import QuietCastCore

@Suite("Watch payload")
struct WatchNowPlayingPayloadTests {

    private func payload(itemTime: TimeInterval, duration: TimeInterval, rate: Double, updatedAt: Date) -> WatchNowPlayingPayload {
        WatchNowPlayingPayload(
            title: "Title",
            subtitle: "Subtitle",
            chapterTitle: nil,
            artworkJPEG: nil,
            itemTime: itemTime,
            duration: duration,
            rate: rate,
            updatedAt: updatedAt
        )
    }

    @Test("Paused payload does not advance")
    func pausedDoesNotAdvance() {
        let now = Date()
        let item = payload(itemTime: 30, duration: 100, rate: 0, updatedAt: now.addingTimeInterval(-10))
        #expect(item.extrapolatedItemTime(now: now) == 30)
    }

    @Test("Playing payload advances by elapsed time at rate")
    func playingAdvances() {
        let start = Date()
        let item = payload(itemTime: 30, duration: 100, rate: 1, updatedAt: start)
        #expect(item.extrapolatedItemTime(now: start.addingTimeInterval(5)) == 35)
    }

    @Test("A faster speed advances proportionally")
    func fasterSpeedAdvancesProportionally() {
        let start = Date()
        let item = payload(itemTime: 0, duration: 100, rate: 2, updatedAt: start)
        #expect(item.extrapolatedItemTime(now: start.addingTimeInterval(5)) == 10)
    }

    @Test("Extrapolation clamps at the end rather than overshooting")
    func clampsAtDuration() {
        let start = Date()
        let item = payload(itemTime: 95, duration: 100, rate: 1, updatedAt: start)
        #expect(item.extrapolatedItemTime(now: start.addingTimeInterval(30)) == 100)
    }

    @Test("Extrapolation does not go negative for a stale payload")
    func clampsAtZero() {
        let start = Date()
        let item = payload(itemTime: 0, duration: 100, rate: 1, updatedAt: start)
        #expect(item.extrapolatedItemTime(now: start.addingTimeInterval(-5)) == 0)
    }

    @Test("isPlaying reflects rate")
    func isPlayingReflectsRate() {
        let now = Date()
        #expect(payload(itemTime: 0, duration: 100, rate: 1, updatedAt: now).isPlaying)
        #expect(!payload(itemTime: 0, duration: 100, rate: 0, updatedAt: now).isPlaying)
    }
}

@Suite("Watch push decision")
struct WatchPushDecisionTests {

    private func payload(
        title: String = "Title", chapterTitle: String? = nil, itemTime: TimeInterval = 0,
        rate: Double = 1, updatedAt: Date = Date()
    ) -> WatchNowPlayingPayload {
        WatchNowPlayingPayload(
            title: title, subtitle: nil, chapterTitle: chapterTitle, artworkJPEG: nil,
            itemTime: itemTime, duration: 100, rate: rate, updatedAt: updatedAt
        )
    }

    @Test("Always pushes when there is nothing to compare against")
    func pushesWithNoPrevious() {
        #expect(WatchPushDecision.shouldPush(
            previous: nil, current: payload(), now: Date(), lastPushedAt: nil
        ))
    }

    @Test("Does not push for an unchanged, recently-pushed payload")
    func doesNotPushWhenUnchanged() {
        let now = Date()
        let previous = payload(itemTime: 10, updatedAt: now)
        let current = payload(itemTime: 10, updatedAt: now)
        #expect(!WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: now
        ))
    }

    @Test("Pushes when play/pause state changes")
    func pushesOnPlayStateChange() {
        let now = Date()
        let previous = payload(rate: 0, updatedAt: now)
        let current = payload(rate: 1, updatedAt: now)
        #expect(WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: now
        ))
    }

    @Test("Pushes on a title change")
    func pushesOnTitleChange() {
        let now = Date()
        let previous = payload(title: "A", updatedAt: now)
        let current = payload(title: "B", updatedAt: now)
        #expect(WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: now
        ))
    }

    @Test("Pushes on a jump larger than a single playing tick, e.g. a seek")
    func pushesOnLargeTimeJump() {
        let now = Date()
        let previous = payload(itemTime: 10, updatedAt: now)
        let current = payload(itemTime: 40, updatedAt: now)
        #expect(WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: now
        ))
    }

    @Test("Does not push for a small tick consistent with normal playback")
    func doesNotPushOnSmallTimeTick() {
        let now = Date()
        let previous = payload(itemTime: 10, updatedAt: now)
        let current = payload(itemTime: 11, updatedAt: now)
        #expect(!WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: now
        ))
    }

    @Test("Pushes a periodic keepalive while playing, once the interval has elapsed")
    func pushesPeriodicKeepaliveWhilePlaying() {
        let start = Date()
        let previous = payload(itemTime: 10, rate: 1, updatedAt: start)
        let now = start.addingTimeInterval(WatchPushDecision.periodicRefreshInterval)
        let current = payload(itemTime: 10 + WatchPushDecision.periodicRefreshInterval, rate: 1, updatedAt: now)
        #expect(WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: start
        ))
    }

    /// Steady playback between keepalives must be silent.
    ///
    /// `previous` is the last payload *pushed*, not the last one considered, so
    /// its `itemTime` falls further behind real time with every second that
    /// passes. Comparing raw positions therefore crossed the seek threshold
    /// four seconds after every push and pushed again — for the whole length of
    /// an album, on a link the keepalive was supposed to hold to once every
    /// fifteen seconds. On a device that showed up as `WCSession` traffic
    /// roughly four times more often than intended.
    @Test("Ten seconds of ordinary playback between keepalives pushes nothing")
    func doesNotPushDuringSteadyPlayback() {
        let start = Date()
        let previous = payload(itemTime: 10, rate: 1, updatedAt: start)
        // Well past the 3-second seek threshold in raw terms, and well short of
        // the 15-second keepalive.
        for elapsed in stride(from: 1.0, through: 10.0, by: 1.0) {
            let now = start.addingTimeInterval(elapsed)
            let current = payload(itemTime: 10 + elapsed, rate: 1, updatedAt: now)
            #expect(
                !WatchPushDecision.shouldPush(
                    previous: previous, current: current, now: now, lastPushedAt: start
                ),
                "pushed \(elapsed)s into steady playback"
            )
        }
    }

    /// The seek check still has to work once time has passed — extrapolating
    /// the baseline must not extrapolate a real jump away with it.
    @Test("A seek is still detected several seconds after the last push")
    func pushesOnSeekAfterTimeHasPassed() {
        let start = Date()
        let previous = payload(itemTime: 10, rate: 1, updatedAt: start)
        let now = start.addingTimeInterval(5)
        // Playback alone would put this at 15; the listener jumped to 60.
        let current = payload(itemTime: 60, rate: 1, updatedAt: now)
        #expect(WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: start
        ))
    }

    @Test("Does not send a keepalive while paused, even after a long gap")
    func noKeepaliveWhilePaused() {
        let start = Date()
        let previous = payload(itemTime: 10, rate: 0, updatedAt: start)
        let now = start.addingTimeInterval(WatchPushDecision.periodicRefreshInterval * 2)
        let current = payload(itemTime: 10, rate: 0, updatedAt: now)
        #expect(!WatchPushDecision.shouldPush(
            previous: previous, current: current, now: now, lastPushedAt: start
        ))
    }
}
