import Foundation

/// Where an announcement reaches the listener: `UNUserNotificationCenter` on
/// iOS (`EpisodeNotifier`), `NotificationManager` on Android.
///
/// Only the two things a platform owns. What is new, what to say and what has
/// already been said are `EpisodeAnnouncer`'s, so both apps say the same.
@MainActor
public protocol AnnouncementPosting {
    /// Whether the system will show what is posted. A permission refused or
    /// never asked is `false`, and the sweep then announces nothing.
    func mayPost() async -> Bool
    /// Hands one notification to the system, to show now.
    func post(_ announcement: EpisodeAnnouncement) async throws
}

/// Announces whatever of a sweep's episodes has not been announced before.
///
/// Moved from iOS's `EpisodeNotifier` so the Android app's notifications follow
/// the same rules, including the one that cost a fix: only what actually
/// posted is remembered.
@MainActor
public struct EpisodeAnnouncer {
    private let poster: any AnnouncementPosting
    private let announced: AnnouncedEpisodes

    private static let log = QuietLog(category: "notifications")

    public init(poster: any AnnouncementPosting, announced: AnnouncedEpisodes = AnnouncedEpisodes()) {
        self.poster = poster
        self.announced = announced
    }

    /// - Returns: how many notifications were posted, for the log.
    @discardableResult
    public func announce(_ episodes: [NewEpisode]) async -> Int {
        guard !episodes.isEmpty else { return 0 }
        guard await poster.mayPost() else {
            // Denied or never asked. Silently doing nothing is right: the sweep
            // still ran and still downloaded, and nagging about a permission is
            // the settings screen's job, not a background task's.
            return 0
        }

        let fresh = announced.unannounced(from: episodes)
        guard !fresh.isEmpty else { return 0 }

        let announcements = EpisodeAnnouncements.build(for: fresh)
        var posted: [EpisodeAnnouncement] = []
        for announcement in announcements {
            do {
                try await poster.post(announcement)
                posted.append(announcement)
            } catch {
                Self.log.error("Could not post announcement: \(LogSafe.describe(error), privacy: .public)")
            }
        }

        // **Only what actually posted.** This used to remember every fresh
        // episode whatever happened above, the opposite of what its comment
        // promised: a post the system refused was never tried again. A summary
        // stands for every episode it counts, so its success covers them all.
        let delivered = fresh.filter { episode in
            posted.contains { $0.episodeID == nil || $0.episodeID == episode.id }
        }
        announced.remember(delivered)
        Self.log.info(
            "Posted \(posted.count, privacy: .public) of \(announcements.count, privacy: .public) notification(s) for \(fresh.count, privacy: .public) new episode(s)"
        )
        return posted.count
    }
}

/// One podcast sweep, and the two questions asked before it: is anything it
/// does switched on, and has one run recently enough already.
///
/// Moved from iOS's `PodcastBackgroundRefresh`, which keeps only what iOS owns
/// (`BGTaskScheduler`), as Android's job service keeps only what Android owns.
@MainActor
public enum PodcastRefresh {

    /// The soonest the system is asked to wake the app for another sweep. A
    /// floor, not a schedule: iOS and Android both usually take longer.
    public static let earliestInterval: TimeInterval = 2 * 60 * 60

    /// How long a sweep on coming to the foreground waits after the last one:
    /// switching to Messages and back must not mean asking the server again.
    public static let foregroundInterval: TimeInterval = 30 * 60

    /// Whether anything the refresh does is switched on. Neither is by
    /// default, and a wake with nothing to do signed in to every server.
    public static func isWanted(by services: AppServices) -> Bool {
        services.pro.downloadsNewEpisodes() || services.listening.announcesNewEpisodes || services.pro.keepsNextListen()
    }

    /// Whether a sweep on coming to the foreground is due.
    ///
    /// A background wake is granted sparingly, and later the less an app is
    /// used, so "download new episodes automatically" would read as switched on
    /// and doing nothing if it waited for one. The app already open is the far
    /// more common moment.
    public static func isDue(
        for services: AppServices,
        minimumInterval: TimeInterval = foregroundInterval,
        now: Date = Date()
    ) -> Bool {
        guard let lastSweep = PodcastAutoDownloader(downloads: services.downloads).lastSweep else { return true }
        return now.timeIntervalSince(lastSweep) >= minimumInterval
    }

    /// One sweep: find what is new, download it if asked to, announce it if
    /// asked to. Shared by both apps' background wakes and their foreground
    /// checks, so none of them can drift.
    ///
    /// - Returns: how many new episodes the server reported.
    @discardableResult
    public static func run(services: AppServices, poster: any AnnouncementPosting) async -> Int {
        let wantsDownloads = services.pro.downloadsNewEpisodes()
        let wantsAnnouncements = services.listening.announcesNewEpisodes
        // Neither job is wanted, so do not spend the listener's battery or their
        // server's bandwidth discovering something nobody asked to know. Asked
        // **before** signing in: this came after it, so every wake, for every
        // listener, signed in to every server for nothing (AR6).
        guard isWanted(by: services) else { return 0 }

        // Not `bootstrap()` alone: that connects the servers and hands them to
        // nothing, so an auto-download from a background wake was dropped by
        // `DownloadManager.download` for want of a server.
        await services.prepareForBackgroundWork()

        // A place the last pause could not send (§3.113). The servers are
        // attached now, and this wake may be the only time the app runs
        // before the listener picks the book up on something else.
        await services.progress.flush()

        await services.keepNextListen()
        guard wantsDownloads || wantsAnnouncements else { return 0 }

        let episodes = await PodcastAutoDownloader(downloads: services.downloads).sweep(
            server: services.servers.server(providing: .podcast),
            progress: services.progress.knownProgress,
            autoDownload: wantsDownloads
        )

        guard wantsAnnouncements else { return episodes.count }
        await EpisodeAnnouncer(poster: poster).announce(episodes)
        return episodes.count
    }
}
