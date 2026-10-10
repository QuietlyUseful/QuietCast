import Foundation
import Testing
@testable import QuietCastCore

private func newEpisode(show: String, title: String) -> NewEpisode {
    NewEpisode(
        showTitle: show,
        episode: MediaEntry(
            id: MediaID(serverID: UUID(), kind: .podcast, remoteID: show, subID: title),
            role: .episode,
            title: title
        )
    )
}

/// The source strings are English, and these assert on them. Pinned, so the
/// suite passes on a device set to any language (state-of-the-app §3.61).
private let english = Locale(identifier: "en")

@Suite("New episode announcements")
struct EpisodeAnnouncementTests {

    @Test("Nothing found says nothing")
    func silentWhenEmpty() {
        #expect(EpisodeAnnouncements.build(for: [], locale: english).isEmpty)
    }

    @Test("A single episode names its show and its title")
    func oneEpisode() {
        let announcements = EpisodeAnnouncements.build(
            for: [newEpisode(show: "The Rest Is History", title: "Ep 412: The Fall of Rome")],
            locale: english
        )
        #expect(announcements.count == 1)
        #expect(announcements[0].title == "New episode available")
        #expect(announcements[0].body == "The Rest Is History · Ep 412: The Fall of Rome")
        #expect(announcements[0].episodeID != nil, "tapping it should open the episode")
    }

    @Test("Up to the limit, each episode gets its own")
    func fewAreIndividual() {
        let episodes = (1...EpisodeAnnouncements.individualLimit).map {
            newEpisode(show: "Show \($0)", title: "Episode \($0)")
        }
        let announcements = EpisodeAnnouncements.build(for: episodes, locale: english)
        #expect(announcements.count == EpisodeAnnouncements.individualLimit)
        #expect(announcements.allSatisfy { $0.title == "New episode available" })
    }

    /// The case this exists for: a first sweep after a week away, where
    /// announcing each one individually would bury everything else on the lock
    /// screen behind an app the listener did not open.
    @Test("Beyond the limit, one summary replaces the pile")
    func manyCollapse() {
        let episodes = (1...9).map { newEpisode(show: "Show \($0)", title: "Episode \($0)") }
        let announcements = EpisodeAnnouncements.build(for: episodes, locale: english)

        #expect(announcements.count == 1)
        #expect(announcements[0].title == "9 new episodes")
        #expect(announcements[0].episodeID == nil, "a summary has no single episode to open")
    }

    @Test("Every announcement carries a stable, distinct identifier")
    func identifiersAreStable() {
        let episodes = (1...3).map { newEpisode(show: "Show \($0)", title: "Episode \($0)") }
        let first = EpisodeAnnouncements.build(for: episodes, locale: english)
        let again = EpisodeAnnouncements.build(for: episodes, locale: english)

        #expect(first.map(\.identifier) == again.map(\.identifier), "stable across sweeps")
        #expect(Set(first.map(\.identifier)).count == 3, "and distinct from each other")
    }

    /// Two summaries side by side would be worse than either alone, so the
    /// summary always claims the same notification slot.
    @Test("Summaries share one identifier so a new one replaces the old")
    func summaryReplacesItself() {
        let four = (1...4).map { newEpisode(show: "Show \($0)", title: "Episode \($0)") }
        let seven = (1...7).map { newEpisode(show: "Show \($0)", title: "Episode \($0)") }
        #expect(
            EpisodeAnnouncements.build(for: four, locale: english)[0].identifier
                == EpisodeAnnouncements.build(for: seven, locale: english)[0].identifier
        )
    }

    // MARK: - How a summary reads

    @Test("Several episodes of one show read as that show, not as a list of it")
    func oneShowManyEpisodes() {
        let episodes = (1...6).map { newEpisode(show: "99% Invisible", title: "Episode \($0)") }
        #expect(EpisodeAnnouncements.summaryBody(for: episodes, locale: english) == "From 99% Invisible.")
    }

    @Test("Two and three shows are named in full")
    func smallNumbersAreNamed() {
        let two = [newEpisode(show: "A", title: "1"), newEpisode(show: "B", title: "2")]
        #expect(EpisodeAnnouncements.summaryBody(for: two, locale: english) == "Across A and B.")

        let three = two + [newEpisode(show: "C", title: "3")]
        #expect(EpisodeAnnouncements.summaryBody(for: three, locale: english) == "Across A, B and C.")
    }

    @Test("Beyond three shows, the rest are counted")
    func largeNumbersAreCounted() {
        let five = ["A", "B", "C", "D", "E"].map { newEpisode(show: $0, title: "1") }
        #expect(EpisodeAnnouncements.summaryBody(for: five, locale: english) == "Across A, B and 3 others.")

        let four = ["A", "B", "C"].map { newEpisode(show: $0, title: "1") }
        #expect(
            EpisodeAnnouncements.summaryBody(for: four + [newEpisode(show: "D", title: "1")], locale: english)
                == "Across A, B and 2 others.",
            "and the count is of shows, not episodes"
        )
    }

    /// The summary hard-codes "others" plural, which is only safe because the
    /// counted branch can never be reached with one remaining. If someone raises
    /// `namedShowsInSummary` to 3, four shows would produce "and 1 others" — so
    /// the invariant is pinned here rather than left to be noticed on a lock
    /// screen.
    @Test("A summary either names every show or counts at least two")
    func summaryNamesEveryShowOrCountsAtLeastTwo() {
        for showCount in 1...12 {
            let episodes = (1...showCount).map { newEpisode(show: "Show \($0)", title: "1") }
            let body = EpisodeAnnouncements.summaryBody(for: episodes, locale: english)
            // Anchored on "and ", so "and 10 others" is not mistaken for
            // "and 0 others" — which is exactly what a plain substring check
            // did on the first run of this test.
            #expect(!body.contains("and 1 others"), "\(showCount) shows produced: \(body)")
            #expect(!body.contains("and 1 other."), "\(showCount) shows produced: \(body)")
            #expect(!body.contains("and 0 others"), "\(showCount) shows produced: \(body)")
        }
    }

    @Test("Repeated shows are named once")
    func showsDeduplicate() {
        let episodes = [
            newEpisode(show: "A", title: "1"),
            newEpisode(show: "A", title: "2"),
            newEpisode(show: "B", title: "3"),
            newEpisode(show: "A", title: "4")
        ]
        #expect(EpisodeAnnouncements.summaryBody(for: episodes, locale: english) == "Across A and B.")
    }
}
