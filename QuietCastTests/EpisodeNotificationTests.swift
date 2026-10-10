import Foundation
import Testing
import UserNotifications
@testable import QuietCast
@testable import QuietCastCore

private func newEpisode(show: String = "Field Notes", title: String = "Low Tide") -> NewEpisode {
    NewEpisode(
        showTitle: show,
        episode: MediaEntry(
            id: MediaID(
                serverID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                kind: .podcast,
                remoteID: "show-\(show)",
                subID: "ep-\(title)"
            ),
            role: .episode,
            title: title
        )
    )
}

/// What a new-episode notification says, what it carries, and what posting
/// one records.
@Suite("New episode notifications")
struct EpisodeNotificationTests {

    // MARK: - Copy

    /// Every title and body used to be a plain Swift string in Core, outside
    /// `CoreStrings`, so the lock screen read English in all nine other
    /// languages the app ships.
    @Test("The announcement is written in the reader's language")
    func announcementIsLocalised() {
        let german = EpisodeAnnouncements.build(for: [newEpisode()], locale: Locale(identifier: "de"))
        #expect(german.first?.title == "Neue Folge verfügbar")

        let english = EpisodeAnnouncements.build(for: [newEpisode()], locale: Locale(identifier: "en"))
        #expect(english.first?.title == "New episode available")
    }

    // MARK: - Where a tap leads

    @Test("A tap on one episode's notification opens its show")
    func tapOpensTheShow() throws {
        let episode = newEpisode()
        let announcement = try #require(EpisodeAnnouncements.build(for: [episode]).first)

        let show = try #require(EpisodeNotificationRoute.show(from: EpisodeNotificationRoute.userInfo(for: announcement)))

        #expect(show.role == .podcast)
        #expect(show.id.remoteID == episode.episode.id.remoteID)
        #expect(show.id.serverID == episode.episode.id.serverID)
        #expect(show.id.subID == nil, "the show, not the episode")
        #expect(show.title == "Field Notes")
    }

    @Test("A summary, or anything unreadable, opens nothing in particular")
    func unreadablePayloadsOpenNothing() {
        let many = (0..<6).map { newEpisode(show: "Show \($0)", title: "Ep \($0)") }
        let summary = EpisodeAnnouncements.build(for: many)
        #expect(summary.count == 1)
        #expect(EpisodeNotificationRoute.show(from: EpisodeNotificationRoute.userInfo(for: summary[0])) == nil)

        #expect(EpisodeNotificationRoute.show(from: [:]) == nil)
        #expect(EpisodeNotificationRoute.show(from: ["episodeID": "not an id"]) == nil)
        #expect(EpisodeNotificationRoute.show(from: ["episodeID": 42]) == nil)
    }

    // MARK: - Posting

    @MainActor
    private func notifier(
        status: UNAuthorizationStatus,
        failing: Set<String> = [],
        defaults: UserDefaults
    ) -> (EpisodeNotifier, () -> [String]) {
        var posted: [String] = []
        let notifier = EpisodeNotifier(
            announced: AnnouncedEpisodes(defaults: defaults),
            currentAuthorisation: { status },
            post: { request in
                if failing.contains(request.identifier) {
                    throw NSError(domain: "test", code: 1)
                }
                posted.append(request.identifier)
            }
        )
        return (notifier, { posted })
    }

    @MainActor
    @Test("An episode whose notification failed to post is not marked announced")
    func failedPostIsNotRemembered() async {
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let good = newEpisode(title: "Posted")
        let bad = newEpisode(title: "Refused")
        let (notifier, _) = notifier(
            status: .authorized,
            failing: ["episode.\(bad.episode.id.description)"],
            defaults: defaults
        )

        await notifier.announce([good, bad])

        // The refused one must still be announceable next time, which is what
        // `announce`'s own comment always promised.
        let remembered = AnnouncedEpisodes(defaults: defaults).identifiers
        #expect(remembered == [good.episode.id.description])
    }

    @MainActor
    @Test("A provisional grant is permission to post quietly")
    func provisionalPermissionPosts() async {
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let (notifier, posted) = notifier(status: .provisional, defaults: defaults)

        await notifier.announce([newEpisode()])

        #expect(posted().count == 1)
    }

    @MainActor
    @Test("Denied permission posts nothing and remembers nothing")
    func deniedPostsNothing() async {
        let defaults = UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        let (notifier, posted) = notifier(status: .denied, defaults: defaults)

        await notifier.announce([newEpisode()])

        #expect(posted().isEmpty)
        #expect(AnnouncedEpisodes(defaults: defaults).identifiers.isEmpty)
    }
}
