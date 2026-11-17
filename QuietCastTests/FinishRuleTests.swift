import Foundation
import Testing
@testable import QuietCastCore

/// The app and Audiobookshelf must reach the same verdict on "finished".
///
/// Everything here is checked against `MediaProgress.applyProgressUpdate` in the
/// Audiobookshelf server, including which comparisons are strict.
@Suite("Finish rule")
struct FinishRuleTests {

    @Test("A thirty-second threshold means thirty seconds, not five")
    func honoursConfiguredTimeRemaining() {
        // The reported case: the library is set to 30s, so an episode with 25s
        // left is finished. The old hardcoded five seconds said it was not, and
        // the episode sat in Continue listening while the web player had already
        // retired it.
        let rule = FinishRule(timeRemaining: 30)
        #expect(rule.isFinished(position: 3_575, duration: 3_600))
        #expect(!rule.isFinished(position: 3_565, duration: 3_600))
    }

    @Test("The boundary is strictly less than, as the server has it")
    func boundaryMatchesTheServer() {
        // `shouldMarkAsFinished = timeRemaining < markAsFinishedTimeRemaining`.
        // Exactly at the threshold is *not* finished on either side.
        let rule = FinishRule(timeRemaining: 30)
        #expect(!rule.isFinished(position: 3_570, duration: 3_600))
        #expect(rule.isFinished(position: 3_570.5, duration: 3_600))
    }

    @Test("Percent complete wins over time remaining when set")
    func percentTakesPrecedence() {
        // The server checks percent first and only falls back to the time rule.
        // 95% of an hour is 3,420s — reached long before ten seconds remain.
        let rule = FinishRule(timeRemaining: 10, percentComplete: 95)
        #expect(rule.isFinished(position: 3_500, duration: 3_600))
        #expect(!rule.isFinished(position: 3_400, duration: 3_600))
    }

    @Test("A zero percent setting falls back to time remaining")
    func zeroPercentIsNotAPercentRule() {
        // `!isNullOrNaN(percent) && percent > 0` — zero means unset, and reading
        // it as a rule would mark everything past the first frame finished.
        let rule = FinishRule(timeRemaining: 10, percentComplete: 0)
        #expect(!rule.isFinished(position: 60, duration: 3_600))
        #expect(rule.isFinished(position: 3_595, duration: 3_600))
    }

    @Test("Unknown or zero duration is never finished")
    func needsADuration() {
        // The server guards the whole block with `if (this.duration)`. Guessing
        // here would mark a book complete on the strength of a number we do not
        // have.
        let rule = FinishRule(timeRemaining: 30)
        #expect(!rule.isFinished(position: 3_600, duration: nil))
        #expect(!rule.isFinished(position: 3_600, duration: 0))
    }

    @Test("The default is Audiobookshelf's own default, ten seconds")
    func defaultMatchesTheServer() {
        // Not a number of this app's invention: before a server has been asked,
        // agreeing with what it would do unconfigured is the closest to right.
        #expect(FinishRule.audiobookshelfDefault.timeRemaining == 10)
        #expect(FinishRule.audiobookshelfDefault.percentComplete == nil)
    }
}

@Suite("Audiobookshelf finish settings")
struct AudiobookshelfFinishSettingsTests {

    private func decodeLibraries(_ json: String) throws -> [AudiobookshelfServer.LibrariesResponse.Library] {
        try JSONDecoder()
            .decode(AudiobookshelfServer.LibrariesResponse.self, from: Data(json.utf8))
            .libraries
    }

    @Test("Reads the library's mark-as-finished setting")
    func readsTimeRemaining() throws {
        let libraries = try decodeLibraries(
            """
            {"libraries":[{"id":"lib-1","name":"Podcasts","mediaType":"podcast",
            "settings":{"coverAspectRatio":1,"markAsFinishedTimeRemaining":30,
            "markAsFinishedPercentComplete":null}}]}
            """
        )
        let rule = AudiobookshelfServer.finishRule(for: libraries[0].settings)
        #expect(rule.timeRemaining == 30)
        #expect(rule.percentComplete == nil)
    }

    @Test("Reads a percent setting")
    func readsPercentComplete() throws {
        let libraries = try decodeLibraries(
            """
            {"libraries":[{"id":"lib-1","name":"Books","mediaType":"book",
            "settings":{"markAsFinishedTimeRemaining":10,"markAsFinishedPercentComplete":98}}]}
            """
        )
        #expect(AudiobookshelfServer.finishRule(for: libraries[0].settings).percentComplete == 98)
    }

    @Test("A server too old to have the setting falls back to the default")
    func toleratesMissingSettings() throws {
        // The whole `settings` object, or either key inside it, can be absent —
        // and a decode failure here would take the library list down with it.
        let libraries = try decodeLibraries(
            """
            {"libraries":[
              {"id":"lib-1","name":"Books","mediaType":"book"},
              {"id":"lib-2","name":"Podcasts","mediaType":"podcast","settings":{"coverAspectRatio":1}}
            ]}
            """
        )
        #expect(libraries.count == 2)
        for library in libraries {
            #expect(AudiobookshelfServer.finishRule(for: library.settings) == .audiobookshelfDefault)
        }
    }
}

@Suite("Progress push payload")
struct ProgressPushPayloadTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000009")!

    private func episode(position: TimeInterval, duration: TimeInterval?, finished: Bool) -> LocalProgress {
        LocalProgress(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show-1", subID: "ep-1"),
            position: position,
            duration: duration,
            isFinished: finished,
            updatedAt: Date()
        )
    }

    @Test("The push carries the library's threshold")
    func sendsTheRule() {
        // `PATCH /api/me/progress` applies the rule from the *payload*; with
        // these absent the server silently used its own ten seconds, so a
        // 30-second library disagreed with itself.
        let body = AudiobookshelfServer.progressBody(
            for: episode(position: 3_575, duration: 3_600, finished: true),
            rule: FinishRule(timeRemaining: 30)
        )
        #expect(body["markAsFinishedTimeRemaining"] as? TimeInterval == 30)
        #expect(body["markAsFinishedPercentComplete"] == nil)
    }

    @Test("A percent rule is sent too")
    func sendsThePercentRule() {
        let body = AudiobookshelfServer.progressBody(
            for: episode(position: 3_500, duration: 3_600, finished: true),
            rule: FinishRule(timeRemaining: 10, percentComplete: 95)
        )
        #expect(body["markAsFinishedPercentComplete"] as? Double == 95)
    }

    @Test("Marking played with no known duration does not send a position")
    func finishedWithoutDurationOmitsCurrentTime() {
        // `setFinished` stores position zero when it has no duration. The server
        // un-finishes anything whose `currentTime` changed without clearing the
        // threshold, so sending that zero marked the episode played and then
        // immediately unplayed, inside one request.
        let body = AudiobookshelfServer.progressBody(
            for: episode(position: 0, duration: nil, finished: true),
            rule: .audiobookshelfDefault
        )
        #expect(body["isFinished"] as? Bool == true)
        #expect(body["currentTime"] == nil)
    }

    @Test("Marking unplayed still sends the position it was reset to")
    func unfinishedAlwaysSendsCurrentTime() {
        let body = AudiobookshelfServer.progressBody(
            for: episode(position: 0, duration: nil, finished: false),
            rule: .audiobookshelfDefault
        )
        #expect(body["isFinished"] as? Bool == false)
        #expect(body["currentTime"] as? TimeInterval == 0)
    }

    @Test("A known duration sends position, duration and fraction")
    func ordinaryPushIsUnchanged() {
        let body = AudiobookshelfServer.progressBody(
            for: episode(position: 900, duration: 3_600, finished: false),
            rule: FinishRule(timeRemaining: 30)
        )
        #expect(body["currentTime"] as? TimeInterval == 900)
        #expect(body["duration"] as? TimeInterval == 3_600)
        #expect(body["progress"] as? Double == 0.25)
    }

    @Test("A deleted episode is a permanent failure; being offline is not")
    func classifiesPushFailures() {
        // One dead entry used to hold the whole outbox shut, because `flush`
        // marks a batch pushed all-or-nothing.
        #expect(AudiobookshelfServer.isPermanentPushFailure(.httpStatus(code: 404, detail: nil)))
        #expect(AudiobookshelfServer.isPermanentPushFailure(.httpStatus(code: 400, detail: nil)))
        #expect(!AudiobookshelfServer.isPermanentPushFailure(.network(detail: "offline")))
        // Renewing the token fixes this one, so it must stay queued.
        #expect(!AudiobookshelfServer.isPermanentPushFailure(.httpStatus(code: 401, detail: nil)))
        #expect(!AudiobookshelfServer.isPermanentPushFailure(.notAuthenticated))
    }
}

/// The question a screen asks: is what is playing finished? Answered by the
/// server's rule, never a copy of it.
@Suite("Finished, as a screen asks it")
@MainActor
struct FinishedQuestionTests {

    private func coordinator(rule: FinishRule?) async -> (ProgressCoordinator, URL) {
        let directory = URL.temporaryDirectory.appending(path: "quietcast-finished-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ProgressStore(directory: directory)
        if let rule { await store.setFinishRules([.audiobook: rule]) }
        let coordinator = ProgressCoordinator(store: store)
        await coordinator.loadLocalPositions()
        return (coordinator, directory)
    }

    private let book = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")

    /// The spoken player's Mark played button said "Mark played" seven
    /// seconds from the end of a book the store already counted as finished.
    @Test("Seven seconds from the end is finished by Audiobookshelf's default")
    func defaultRuleCoversTheGap() async {
        let (progress, directory) = await coordinator(rule: nil)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(progress.isFinished(book, position: 3_593, duration: 3_600))
        #expect(!progress.isFinished(book, position: 3_589, duration: 3_600))
    }

    @Test("A library's own threshold is the one the screen uses")
    func configuredRuleIsUsed() async {
        let (progress, directory) = await coordinator(rule: FinishRule(timeRemaining: 60))
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(progress.isFinished(book, position: 3_545, duration: 3_600))
        #expect(!progress.isFinished(book, position: 3_530, duration: 3_600))
    }
}
