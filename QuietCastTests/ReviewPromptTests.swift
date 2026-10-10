import Foundation
import Testing
@testable import QuietCastCore

/// When the app has earned an App Store prompt, and when it has not.
///
/// Every one of these would otherwise take days of wall-clock time to observe,
/// which is the reason the rule is a pure function over a value rather than a
/// set of `UserDefaults` reads inside a view.
@Suite("Review prompt")
struct ReviewPromptRuleTests {

    private let version = "1.0"
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    /// A listener who has come back on enough days, long enough ago, and has
    /// never been asked. Every test below names only what it changes.
    private func earned(
        listeningDays: Int = ReviewPromptRule.daysNeeded,
        firstListenedDaysAgo: Double = 30,
        lastAsked: Date? = nil,
        asks: Int = 0,
        lastAskedVersion: String? = nil
    ) -> ReviewPromptState {
        ReviewPromptState(
            firstListened: now.addingTimeInterval(-firstListenedDaysAgo * 24 * 60 * 60),
            listeningDays: listeningDays,
            lastAsked: lastAsked,
            asks: asks,
            lastAskedVersion: lastAskedVersion
        )
    }

    private func ask(_ state: ReviewPromptState, isPlaying: Bool = false) -> Bool {
        ReviewPromptRule.shouldAsk(state, version: version, isPlaying: isPlaying, now: now)
    }

    @Test("A settled listener is asked")
    func settledListenerIsAsked() {
        #expect(ask(earned()))
    }

    /// The one case that is actively rude. This app is used in a car and in a
    /// kitchen, where a modal alert is dismissed blind — and a blind dismissal
    /// spends the same allowance as a considered one.
    @Test("Nothing is asked over playback")
    func playingIsNeverInterrupted() {
        #expect(!ask(earned(), isPlaying: true))
    }

    @Test("A weekend of heavy use is not five days of coming back")
    func evaluatingIsNotSettling() {
        // Every day-count condition met, on an app installed yesterday.
        #expect(!ask(earned(listeningDays: 20, firstListenedDaysAgo: 1)))
    }

    @Test("Four days is not five")
    func daysAreCounted() {
        #expect(!ask(earned(listeningDays: ReviewPromptRule.daysNeeded - 1)))
        #expect(ask(earned(listeningDays: ReviewPromptRule.daysNeeded)))
    }

    @Test("Somebody who has never played anything is never asked")
    func nothingListenedToIsNeverAsked() {
        #expect(!ask(ReviewPromptState()))
    }

    /// StoreKit shows at most three prompts in 365 days and silently does
    /// nothing on the fourth, without telling the caller. Asking past the
    /// ceiling spends the allowance on prompts nobody sees.
    @Test("The ceiling is a ceiling")
    func threeAsksIsAllThereEverIs() {
        #expect(!ask(earned(
            lastAsked: now.addingTimeInterval(-400 * 24 * 60 * 60),
            asks: ReviewPromptRule.mostAsks,
            lastAskedVersion: "0.9"
        )))
    }

    @Test("A second ask waits out the gap, however many versions ship meanwhile")
    func asksAreSpacedOut() {
        let recently = now.addingTimeInterval(-30 * 24 * 60 * 60)
        #expect(!ask(earned(lastAsked: recently, asks: 1, lastAskedVersion: "0.9")))

        let longAgo = now.addingTimeInterval(-200 * 24 * 60 * 60)
        #expect(ask(earned(lastAsked: longAgo, asks: 1, lastAskedVersion: "0.9")))
    }

    @Test("The same version never asks twice")
    func oneAskPerVersion() {
        // Old enough for the gap, but it is still this build doing the asking.
        let longAgo = now.addingTimeInterval(-200 * 24 * 60 * 60)
        #expect(!ask(earned(lastAsked: longAgo, asks: 1, lastAskedVersion: version)))
    }
}

@Suite("Review prompt storage")
@MainActor
struct ReviewPromptStorageTests {

    private func prompt(
        _ defaults: UserDefaults,
        version: String = "1.0"
    ) -> ReviewPrompt {
        // A fixed calendar, so a run at 23:59 UTC does not decide a test.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return ReviewPrompt(defaults: defaults, version: version, calendar: calendar)
    }

    private func scratch() -> UserDefaults {
        let name = "quietcast.tests.\(UUID().uuidString)"
        UserDefaults().removePersistentDomain(forName: name)
        return UserDefaults(suiteName: name)!
    }

    private let midday = Date(timeIntervalSince1970: 1_780_000_000)
    private var nextDay: Date { midday.addingTimeInterval(24 * 60 * 60) }

    /// `onActiveItemChanged` fires once per **track**, so an album counts twelve
    /// times unless this deduplicates — which would turn "came back on five
    /// days" into "played five songs one evening".
    @Test("An album of tracks is one day, not twelve")
    func oneDayIsCountedOnce() {
        let review = prompt(scratch())
        for _ in 0..<12 { review.recordListening(now: midday) }
        #expect(review.state.listeningDays == 1)

        review.recordListening(now: nextDay)
        #expect(review.state.listeningDays == 2)
    }

    @Test("The first listen is when the clock starts, not the install")
    func firstListenIsRecordedOnce() {
        let review = prompt(scratch())
        review.recordListening(now: midday)
        review.recordListening(now: nextDay)
        #expect(review.state.firstListened == midday)
    }

    @Test("Days survive a relaunch")
    func countsArePersisted() {
        let defaults = scratch()
        let first = prompt(defaults)
        first.recordListening(now: midday)
        first.recordListening(now: nextDay)

        let relaunched = prompt(defaults)
        #expect(relaunched.state.listeningDays == 2)
        #expect(relaunched.state.firstListened == midday)
    }

    /// `requestReview` reports nothing back — not whether it appeared, not what
    /// was chosen. Treating a silent no-op as "not asked" would retry it on
    /// every launch forever.
    @Test("Asking is recorded whether or not anything appeared")
    func askingIsRecorded() {
        let defaults = scratch()
        let review = prompt(defaults)
        review.recordAsked(now: midday)

        #expect(review.state.asks == 1)
        #expect(review.state.lastAskedVersion == "1.0")
        #expect(prompt(defaults).state.lastAsked == midday)
        // And this build will not ask again, whatever else changes.
        #expect(!review.isDue(isPlaying: false, now: midday.addingTimeInterval(3_600)))
    }

    @Test("A fresh install is not due")
    func freshInstallIsNotDue() {
        #expect(!prompt(scratch()).isDue(isPlaying: false, now: midday))
    }
}
