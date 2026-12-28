import Foundation

/// What each Settings row says, moved from iOS's `SettingsRootView` so
/// Android's Settings says the same. The rows themselves are each app's.
@MainActor
public enum SettingsSummary {

    public static func servers(_ servers: ServerStore) -> String {
        let connected = servers.connections.filter(\.status.isConnected)
        if connected.isEmpty {
            return servers.hasAnyServer
                ? CoreStrings.text("Not reachable")
                : CoreStrings.text("Connect Navidrome or Audiobookshelf")
        }
        return connected.map(\.descriptor.kind.displayName).joined(separator: " · ")
    }

    public static func pro(isPro: Bool) -> String {
        if isPro { return CoreStrings.text("Unlocked. Thank you.") }
        #if os(Android)
        return CoreStrings.text("Unlimited downloads and your library in Android Auto")
        #else
        return CoreStrings.text("Unlimited downloads and your library in CarPlay")
        #endif
    }

    public static func downloads(allowsCellular: Bool) -> String {
        allowsCellular ? CoreStrings.text("Wi-Fi and mobile data") : CoreStrings.text("Wi-Fi only")
    }

    /// Says what is actually switched on, so the row is not a mystery door.
    public static func podcasts(announces: Bool, downloadsNew: Bool) -> String {
        switch (announces, downloadsNew) {
        case (true, true): CoreStrings.text("Notify and download new episodes")
        case (true, false): CoreStrings.text("Notify about new episodes")
        case (false, true): CoreStrings.text("Download new episodes")
        // The row's value, like the three above. "New episodes" was the
        // name of the page again, and said nothing about what was set.
        case (false, false): CoreStrings.text("No notifications or downloads")
        }
    }

    /// What is on disk, in words rather than in a formatter's idea of them:
    /// `ByteCountFormatter` renders nought bytes as "Zero KB", so a fresh
    /// install read "0 downloads · Zero KB". There is a sentence for this state.
    public static func storage(count: Int, bytes: Int64) -> String {
        guard count > 0 else { return CoreStrings.text("Nothing downloaded") }
        // A plural key, not a ternary: Arabic has six forms of it.
        return "\(CoreStrings.text("\(count) downloads")) · \(Self.bytes(bytes))"
    }

    /// The Refresh libraries row, in each of its states.
    public enum Refresh: Sendable {
        case idle, refreshing, done

        public var subtitle: String {
            switch self {
            case .idle: CoreStrings.text("Fetch everything again from your servers")
            case .refreshing: CoreStrings.text("Refreshing…")
            case .done: CoreStrings.text("Up to date with your servers")
            }
        }
    }

    /// A size on disk, as both apps write it.
    nonisolated public static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// The download settings, read and written in one place: each writes its
/// preference and applies it to the download manager, the same keys
/// `AppServices` reads back at launch. iOS's `DownloadSettingsView` wrote
/// them itself.
@MainActor
public struct DownloadPreferences {
    private let downloads: DownloadManager
    private let defaults: any KeyValueStore

    public init(downloads: DownloadManager, defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.downloads = downloads
        self.defaults = defaults
    }

    /// Off by default: an audiobook can be several hundred megabytes, and
    /// downloads happen where the usage is not seen until afterwards.
    public var allowsCellular: Bool {
        defaults.bool(forKey: PreferenceKey.downloadsAllowCellular)
    }

    public func setAllowsCellular(_ allowed: Bool) async {
        defaults.set(allowed, forKey: PreferenceKey.downloadsAllowCellular)
        await downloads.setAllowsCellular(allowed)
    }

    public var quality: DownloadQuality {
        defaults.string(forKey: PreferenceKey.downloadQuality).flatMap(DownloadQuality.init) ?? .original
    }

    public func setQuality(_ quality: DownloadQuality) {
        defaults.set(quality.rawValue, forKey: PreferenceKey.downloadQuality)
        downloads.preferredQuality = quality
    }

    public var storageLimit: DownloadStorageLimit {
        defaults.string(forKey: PreferenceKey.downloadStorageLimit).flatMap(DownloadStorageLimit.init) ?? .unlimited
    }

    /// - Returns: false when switching it on needs Pro first, as
    ///   `PodcastSettings.setDownloadsNewEpisodes` does.
    @discardableResult
    public func setKeepsNextListen(_ on: Bool, pro: ProStore) -> Bool {
        guard !on || pro.isUnlocked(.automaticDownloads) else { return false }
        defaults.set(on, forKey: PreferenceKey.keepsNextListen)
        return true
    }

    /// Lowering the limit removes the downloads finished longest ago at once.
    public func setStorageLimit(_ limit: DownloadStorageLimit) async {
        defaults.set(limit.rawValue, forKey: PreferenceKey.downloadStorageLimit)
        downloads.storageLimit = limit
        await downloads.enforceStorageLimit()
    }
}

/// What the Storage screen counts, from the download manager.
@MainActor
public enum StorageSummary {
    public static func activeCount(_ downloads: DownloadManager) -> Int {
        downloads.manifests.filter {
            switch $0.state {
            case .queued, .downloading: true
            default: false
            }
        }.count
    }

    /// Downloads that will not play offline: partly fetched, or failed.
    public static func needingAttention(_ downloads: DownloadManager) -> [DownloadManifest] {
        downloads.manifests.filter {
            switch $0.state {
            case .partial, .failed: true
            default: false
            }
        }
    }

    public static func problem(with manifest: DownloadManifest) -> String {
        switch manifest.state {
        case let .failed(reason): reason
        case let .partial(completed, total): CoreStrings.text("\(completed) of \(total) files downloaded")
        default: ""
        }
    }
}

/// Settings › Podcasts' two switches and its Check now.
@MainActor
public enum PodcastSettings {
    /// Shown on only while Pro allows it: the preference may outlive a refund.
    public static func downloadsNewEpisodes(pro: ProStore, defaults: any KeyValueStore = PlatformDefaults.standard) -> Bool {
        pro.downloadsNewEpisodes(defaults: defaults)
    }

    /// - Returns: false when switching it on needs Pro first, and nothing was
    ///   changed; the screen then offers Pro.
    @discardableResult
    public static func setDownloadsNewEpisodes(_ on: Bool, pro: ProStore, defaults: any KeyValueStore = PlatformDefaults.standard) -> Bool {
        guard on else {
            defaults.set(false, forKey: PreferenceKey.autoDownloadsNewEpisodes)
            return true
        }
        guard pro.isUnlocked(.automaticDownloads) else { return false }
        defaults.set(true, forKey: PreferenceKey.autoDownloadsNewEpisodes)
        return true
    }

    /// Check now: the sweep straight away, without waiting for the system to
    /// schedule one, announcing only if that is switched on. Its sentence.
    public static func checkNow(services: AppServices, poster: any AnnouncementPosting) async -> String {
        let episodes = await PodcastAutoDownloader(downloads: services.downloads).sweep(
            server: services.servers.server(providing: .podcast),
            progress: services.progress.knownProgress,
            autoDownload: services.pro.downloadsNewEpisodes()
        )
        if services.listening.announcesNewEpisodes {
            await EpisodeAnnouncer(poster: poster).announce(episodes)
        }
        return episodes.isEmpty
            ? CoreStrings.text("Nothing new.")
            : CoreStrings.text("Found \(episodes.count) new episodes.")
    }
}
