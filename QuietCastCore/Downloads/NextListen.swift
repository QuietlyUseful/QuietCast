import Foundation

/// Keeps what the listener is part way through, and what comes after it, on
/// the device, so a drive or a train does not depend on a signal (§3.104).
///
/// Off until asked for, and part of Pro's automatic downloads. It takes, for
/// books and for podcasts separately:
/// - the one they are part way through;
/// - once that is nearly done, or finished, the next book in its series;
/// - the next episodes of the show, in the order they came out.
///
/// It never fetches the same thing twice. Something the listener removed, or
/// the storage limit took back, was a decision.
@MainActor
public final class NextListen {

    /// How far through a book is close enough to its end to want the next one.
    nonisolated static let nearlyDone = 0.75
    nonisolated static let episodesAhead = 2
    /// A book put down longer ago than this is not what they are listening to.
    nonisolated static let recently: TimeInterval = 14 * 24 * 60 * 60
    /// A second look at the same place: for an episode published since, and,
    /// sooner, for a server that did not answer.
    nonisolated static let interval: TimeInterval = 2 * 60 * 60
    nonisolated static let retryInterval: TimeInterval = 5 * 60
    /// 128 kbps, for judging whether something fits before its size is known.
    nonisolated static let bytesPerSecond = 16_000.0
    private nonisolated static let remembered = 300
    private nonisolated static let askedKey = "quietcast.downloads.nextListen.asked"

    /// What to keep: things to have themselves, and things to have what
    /// follows. Worked out from positions alone, with no request.
    struct Plan: Equatable {
        var items: [MediaID] = []
        var following: [MediaID] = []
        var isEmpty: Bool { items.isEmpty && following.isEmpty }
    }

    private let downloads: DownloadManager
    private let defaults: any KeyValueStore
    private var last: (plan: Plan, at: Date, answered: Bool)?
    private var isRunning = false

    public init(downloads: DownloadManager, defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.downloads = downloads
        self.defaults = defaults
    }

    nonisolated static func plan(for progress: [MediaID: LocalProgress], now: Date = Date()) -> Plan {
        var plan = Plan()
        for kind in [MediaKind.audiobook, .podcast] {
            let recent = progress.values
                .filter {
                    $0.id.kind == kind && now.timeIntervalSince($0.updatedAt) < recently
                        && ($0.isFinished || $0.position > HomeStore.startedThreshold)
                }
                .sorted { $0.updatedAt > $1.updatedAt }
            let current = recent.first { !$0.isFinished }
            if let current {
                plan.items.append(current.id)
                let isNearlyDone = (current.duration ?? 0) > 0 && current.position / (current.duration ?? 1) >= nearlyDone
                if kind == .podcast || isNearlyDone { plan.following.append(current.id) }
            }
            // Just finished, and nothing taken up since.
            if let newest = recent.first, newest.isFinished { plan.following.append(newest.id) }
        }
        return plan
    }

    /// Whether there is anything to ask the server. Cheap: it is asked every
    /// ten seconds of playback, which is what makes this work in a car with
    /// the app never opened.
    public func isDue(progress: [MediaID: LocalProgress], now: Date = Date()) -> Bool {
        guard !isRunning, downloads.admitsAutomaticDownloads else { return false }
        let plan = Self.plan(for: progress, now: now)
        guard !plan.isEmpty else { return false }
        guard let last, last.plan == plan else { return true }
        return now.timeIntervalSince(last.at) >= (last.answered ? Self.interval : Self.retryInterval)
    }

    /// - Returns: how many downloads were started.
    @discardableResult
    public func run(server: (any MediaServer)?, progress: [MediaID: LocalProgress], now: Date = Date()) async -> Int {
        guard let server, isDue(progress: progress, now: now) else { return 0 }
        isRunning = true
        defer { isRunning = false }
        let plan = Self.plan(for: progress, now: now)
        var answered = true
        var started = 0

        var wanted = plan.items.map { (id: $0, entry: MediaEntry?.none) }
        for id in plan.following {
            do {
                let next = try await server.following(id)
                    .filter { progress[$0.id]?.isFinished != true }
                    .prefix(id.kind == .podcast ? Self.episodesAhead : 1)
                wanted += next.map { ($0.id, $0) }
            } catch {
                answered = false
            }
        }

        var promised = 0.0
        for (id, known) in wanted where id.serverID == server.id && !hasAsked(for: id) {
            guard !Task.isCancelled else { answered = false; break }
            // Here already, by the listener's own hand: remembered, so taking
            // it off again is not answered by fetching it back.
            guard downloads.manifest(for: id) == nil else { remember(id); continue }
            do {
                let entry = if let known { known } else { try await server.entry(for: id) }
                let item = try await server.downloadItem(for: entry)
                let size = item.timeline.duration * Self.bytesPerSecond
                guard hasRoom(for: promised + size) else { continue }
                if case .queued = await downloads.download(item, from: .automatic) {
                    remember(id)
                    promised += size
                    started += 1
                }
            } catch {
                answered = false
            }
        }

        last = (plan, now, answered)
        if started > 0 {
            DownloadLog.session.info("Keeping what is next: \(started, privacy: .public) download(s) started")
        }
        return started
    }

    /// Never at the cost of something the listener chose: over the limit,
    /// downloads are removed to make room, and this must not cause that.
    private func hasRoom(for bytes: Double) -> Bool {
        guard let limit = downloads.storageLimit.bytes else { return true }
        return Double(downloads.bytesOnDisk) + bytes <= Double(limit)
    }

    private func hasAsked(for id: MediaID) -> Bool {
        defaults.stringArray(forKey: Self.askedKey)?.contains(id.description) == true
    }

    private func remember(_ id: MediaID) {
        let asked = (defaults.stringArray(forKey: Self.askedKey) ?? []) + [id.description]
        defaults.set(Array(asked.suffix(Self.remembered)), forKey: Self.askedKey)
    }
}
