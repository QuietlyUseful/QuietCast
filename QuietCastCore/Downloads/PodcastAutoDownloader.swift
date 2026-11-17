import Foundation

/// Downloads new podcast episodes as they appear.
///
/// The point of a podcast on a phone is that it is already there when you leave
/// the house. Waiting for a manual download means the one morning you forget is
/// the morning you have nothing to listen to.
///
/// Deliberately conservative about what it fetches:
/// - Only episodes newer than the last check, so enabling this does not pull an
///   entire back catalogue.
/// - Only a small number per show, so a feed that publishes daily cannot fill
///   the device while you are not looking.
/// - Never anything already played or already downloaded.
@MainActor
public final class PodcastAutoDownloader {

    /// How many new episodes of one show to take in a sweep, so a show that
    /// publishes daily cannot fill the list, or the device, on its own.
    private static let episodesPerShow = 3
    /// Recent episodes asked for at a time, across every show.
    private static let pageSize = 25
    /// How far back one sweep will page. Four pages is a hundred episodes,
    /// which is more than a week away from a large library produces, and the
    /// caps below stop well before it in any ordinary sweep.
    private static let maximumPages = 4
    /// How many to actually queue in one sweep, across all shows.
    private static let maximumPerSweep = 6
    /// How many new episodes to *report* in one sweep, across all shows.
    ///
    /// Higher than the download cap on purpose. The download cap protects
    /// storage and battery; reporting is just a count in a summary, and
    /// stopping discovery at six would make "12 new episodes" impossible to say
    /// after a week away.
    private static let maximumFoundPerSweep = 40

    private let downloads: DownloadManager
    private let defaults: any KeyValueStore
    private static let lastSweepKey = "quietcast.podcasts.lastAutoDownloadSweep"

    public init(downloads: DownloadManager, defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.downloads = downloads
        self.defaults = defaults
    }

    public var lastSweep: Date? {
        defaults.object(forKey: Self.lastSweepKey) as? Date
    }

    /// Finds everything new since the last sweep, and fetches it if asked to.
    ///
    /// One pass over the server serves both jobs. Discovering new episodes for a
    /// notification and discovering them for a download are the same question,
    /// and asking it twice would mean two round trips per show and two
    /// baselines that could disagree about what "new" means.
    ///
    /// - Parameters:
    ///   - progress: used to skip episodes already finished or part-played, so
    ///     marking one played stops it being fetched *and* stops it being
    ///     announced.
    ///   - autoDownload: whether to queue what it finds. Discovery happens
    ///     either way — a listener who wants to be told about new episodes but
    ///     not to spend the storage is a coherent thing to be.
    /// - Returns: Everything new, whether or not it was downloaded, newest show
    ///   first. Empty if the sweep failed, so a network blip announces nothing
    ///   rather than announcing wrongly.
    @discardableResult
    public func sweep(
        server: (any MediaServer)?,
        progress: [MediaID: LocalProgress],
        autoDownload: Bool = true,
        now: Date = Date()
    ) async -> [NewEpisode] {
        guard let server else { return [] }

        // First run has no baseline, and `episodesPerShow` is what keeps that
        // from treating a whole back catalogue as new.
        let since = lastSweep
        var queued = 0
        var found: [NewEpisode] = []
        var perShow: [String: Int] = [:]
        // A server that repeats a page must not count an episode twice, or
        // queue it twice, or announce 9 new episodes when there are 3.
        var seen: Set<MediaID> = []

        // **Every show's newest episodes, newest first, in one list.** This
        // used to ask for the 25 most recently *added* shows and look inside
        // each, so a listener with more than 25 podcasts never heard of a new
        // episode of anything subscribed longer ago, however often it
        // published. Audiobookshelf's library-wide recent episodes are ordered
        // by publication date across every show, which is the question being
        // asked, and one request answers it for most sweeps.
        do {
            var offset = 0
            paging: for _ in 0..<Self.maximumPages {
                try Task.checkCancellation()
                let page = try await server.browse(
                    BrowseRequest(target: .latestEpisodes, offset: offset, limit: Self.pageSize)
                )

                for episode in page.entries {
                    // A background refresh has seconds, and the expiry handler
                    // cancels this. Stopping here loses nothing: the baseline is
                    // only moved once a sweep completes.
                    try Task.checkCancellation()
                    guard found.count < Self.maximumFoundPerSweep else { break paging }

                    // Newest first, so the first episode older than the last
                    // sweep means everything after it is older too.
                    if let since, let published = episode.publishedAt, published <= since {
                        break paging
                    }

                    guard seen.insert(episode.id).inserted else { continue }
                    let show = episode.id.remoteID
                    guard perShow[show, default: 0] < Self.episodesPerShow else { continue }
                    guard Self.isNew(episode, since: since, progress: progress[episode.id]) else { continue }
                    perShow[show, default: 0] += 1

                    // This endpoint's subtitle is the show's title, filled from
                    // the show itself (`ABSRecentEpisodesResponse.showTitle`).
                    // That is not true of a per-show browse, whose subtitle is
                    // the episode's description; see `NewEpisode`.
                    found.append(NewEpisode(showTitle: episode.subtitle ?? "", episode: episode))

                    // Asked before the episode is resolved, not only when it
                    // is queued: resolving is a request for every new
                    // episode, and used to open a play session on
                    // Audiobookshelf for each (`downloadItem` no longer does).
                    guard autoDownload,
                          downloads.admitsAutomaticDownloads,
                          queued < Self.maximumPerSweep,
                          Self.shouldDownload(
                              episode,
                              since: since,
                              progress: progress[episode.id],
                              isDownloaded: downloads.isDownloaded(episode.id)
                          )
                    else { continue }

                    guard let item = try? await server.downloadItem(for: episode) else { continue }
                    // `.automatic`, so this is never mistaken for a tap: a
                    // free listener's three downloads are theirs to choose.
                    if case .queued = await downloads.download(item, from: .automatic) {
                        queued += 1
                    }
                }

                guard page.hasMore, page.consumedCount > 0 else { break }
                offset += page.consumedCount
            }
        } catch {
            DownloadLog.session.debug(
                "Podcast sweep failed: \(LogSafe.describe(error), privacy: .public)"
            )
            // Not recorded as a sweep, so the next attempt covers the same
            // window, and nothing is announced from a partial answer.
            return []
        }

        defaults.set(now, forKey: Self.lastSweepKey)
        if queued > 0 {
            DownloadLog.session.info(
                "Auto-downloaded \(queued, privacy: .public) new episode(s)"
            )
        }
        return found
    }

    /// Whether an episode has appeared since the last look.
    ///
    /// Split out from `shouldDownload` because the two questions genuinely
    /// differ by one term: an episode already on the device is still *new*, it
    /// simply does not need fetching. Announcing it is the caller's business.
    static func isNew(
        _ episode: MediaEntry,
        since: Date?,
        progress: LocalProgress?
    ) -> Bool {
        guard episode.isPlayable else { return false }
        // Already listened to, in whole or part — the user has it in hand.
        //
        // `HomeStore.startedThreshold`, the one rule every other surface uses.
        // This had its own 30, so an episode dipped into for twenty seconds
        // was in progress on Home and still announced and fetched as new here.
        if let progress, progress.isFinished || progress.position > HomeStore.startedThreshold {
            return false
        }

        guard let published = episode.publishedAt else {
            // No date to judge by. Only on a first run, where taking the newest
            // few is the intent; otherwise it would re-report for ever.
            return since == nil
        }
        guard let since else { return true }
        return published > since
    }

    /// Whether one episode is worth fetching automatically.
    static func shouldDownload(
        _ episode: MediaEntry,
        since: Date?,
        progress: LocalProgress?,
        isDownloaded: Bool
    ) -> Bool {
        guard !isDownloaded else { return false }
        return isNew(episode, since: since, progress: progress)
    }

    /// Forget the baseline, so the next sweep treats the newest episodes as new.
    public func reset() {
        defaults.removeObject(forKey: Self.lastSweepKey)
    }
}
