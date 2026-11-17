import Foundation

/// How much the device is asked to spend on a download.
///
/// Only meaningful against a server that re-encodes — `ServerCapabilities
/// .supportsTranscoding`. Audiobookshelf serves the original file whatever is
/// asked, and the setting says so rather than pretending otherwise.
public enum DownloadQuality: String, CaseIterable, Identifiable, Sendable, Codable {
    case original
    case standard
    case small

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: CoreStrings.text("Original")
        case .standard: CoreStrings.text("Standard")
        case .small: CoreStrings.text("Small")
        }
    }

    /// What the choice costs, in the terms someone deciding actually cares about.
    public var detail: String {
        switch self {
        case .original: CoreStrings.text("Exactly what is on your server. Largest files.")
        case .standard: CoreStrings.text("192 kbps. About half the size, and hard to tell apart.")
        case .small: CoreStrings.text("96 kbps. Fine for speech, noticeably worse for music.")
        }
    }

    public var streamQuality: StreamQuality {
        switch self {
        case .original: .original
        case .standard: .transcoded(maxBitRateKbps: 192, format: "mp3")
        case .small: .transcoded(maxBitRateKbps: 96, format: "mp3")
        }
    }
}

/// A ceiling on what downloads may occupy.
public enum DownloadStorageLimit: String, CaseIterable, Identifiable, Sendable {
    case unlimited
    case twoGigabytes
    case fiveGigabytes
    case tenGigabytes
    case twentyGigabytes

    public var id: String { rawValue }

    public var bytes: Int64? {
        switch self {
        case .unlimited: nil
        case .twoGigabytes: 2 * 1_000_000_000
        case .fiveGigabytes: 5 * 1_000_000_000
        case .tenGigabytes: 10 * 1_000_000_000
        case .twentyGigabytes: 20 * 1_000_000_000
        }
    }

    public var title: String {
        switch self {
        case .unlimited: CoreStrings.text("No limit")
        case .twoGigabytes: CoreStrings.text("2 GB")
        case .fiveGigabytes: CoreStrings.text("5 GB")
        case .tenGigabytes: CoreStrings.text("10 GB")
        case .twentyGigabytes: CoreStrings.text("20 GB")
        }
    }
}

/// What the listener has done with a download, for deciding which goes
/// first when the storage limit is reached.
public enum DownloadListening: Sendable, Equatable {
    /// Finished: the first to go.
    case played
    /// Not started, or music, which has no position to say.
    case untouched
    /// Part-way through, or in a queue the listener can carry on with: the
    /// last to go.
    case inProgress

    var evictionRank: Int {
        switch self {
        case .played: 0
        case .untouched: 1
        case .inProgress: 2
        }
    }
}

/// Decides what to delete when downloads outgrow their limit.
///
/// Pure, and deliberately so: this deletes a listener's audio, and the rule
/// deserves to be readable and tested on its own rather than inferred from a
/// method that also talks to the filesystem.
public enum DownloadEviction {

    /// Items to remove, oldest finished first, until the limit is met.
    ///
    /// Only *completed* downloads are eligible. A part-finished audiobook is
    /// something the listener is waiting on, and deleting it would throw away
    /// the bytes already spent fetching it.
    ///
    /// - Parameters:
    ///   - protecting: what is playing. Deleting the audio out from under the
    ///     player is the one eviction nobody would forgive.
    ///   - keeping: items the listener marked to keep.
    ///   - listening: what the listener has done with each item. **Played
    ///     goes first and part-heard goes last** (§3.91). Ordered by download
    ///     date alone, a book fetched weeks ago and half listened to was
    ///     deleted to make room for an album fetched yesterday, with nothing
    ///     said: when it downloaded is not when the listener was done with it.
    public static func candidates(
        manifests: [DownloadManifest],
        limit: Int64?,
        protecting: MediaID? = nil,
        listening: (MediaID) -> DownloadListening = { _ in .untouched },
        now: Date = Date()
    ) -> [MediaID] {
        guard let limit, limit > 0 else { return [] }

        let total = manifests.reduce(Int64(0)) { $0 + $1.downloadedBytes }
        guard total > limit else { return [] }

        // Least recently finished first. `completedAt` is the honest measure of
        // "you are done with this"; where a manifest predates it being recorded,
        // when it was pinned is the next best thing.
        let eligible = manifests
            .filter { manifest in
                guard case .completed = manifest.state else { return false }
                guard !manifest.isKept else { return false }
                return manifest.id != protecting
            }
            .map { (manifest: $0, rank: listening($0.id).evictionRank) }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return (lhs.manifest.completedAt ?? lhs.manifest.pinnedAt)
                    < (rhs.manifest.completedAt ?? rhs.manifest.pinnedAt)
            }
            .map(\.manifest)

        var freed: Int64 = 0
        var evicted: [MediaID] = []
        for manifest in eligible {
            guard total - freed > limit else { break }
            freed += manifest.downloadedBytes
            evicted.append(manifest.id)
        }
        return evicted
    }
}


/// How many transfers may run at once, given what else the connection is doing.
///
/// **Downloads and playback compete for one pipe and nothing arbitrated.**
/// Three concurrent transfers saturating slow wifi while the player streams a
/// fourth thing is how "Playback stalled; waiting for buffer" was reached — and
/// the cap of three was chosen "to leave a home connection room to stream at the
/// same time", which is an estimate rather than an arbitration. §3.51 removed
/// the worst case by making a *downloaded* track never touch the network; the
/// ordinary case is unchanged, and it is the common one: somebody taps Download
/// on an album and carries on listening to something else.
///
/// Deliberately only bounds what **starts**. A transfer already running is left
/// alone: cancelling it to free bandwidth would throw away bytes the listener
/// has already paid for, which is the trade this is meant to avoid, not make.
/// So the effect arrives as transfers complete rather than immediately, which
/// for the stall being prevented is soon enough.
///
/// **The cap is only kept while this process can keep it.** Off the screen and
/// playing nothing, iOS suspends the app, and a part still waiting for a slot
/// waits until iOS next wakes it: after every running transfer has finished,
/// and with any part started from that wake one iOS may hold until the phone
/// is charging. So leaving the screen hands the whole queue to the background
/// session (`DownloadManager.handOverQueue()`), which carries on without us.
/// Streaming keeps the app running, so the cap stays while it does.
public enum DownloadConcurrency {

    /// Enough that one slow file does not hold up a queue, few enough to leave
    /// a home connection room for something else.
    public static let whileIdle = 3

    /// One, while audio is being streamed. Not zero: a download that stops
    /// entirely for as long as someone is listening never finishes, and the
    /// listener has no way to see why.
    public static let whileStreaming = 1

    /// No cap: off the screen with nothing streaming, every part goes to the
    /// background session at once. See above.
    public static let whileAway = Int.max

    public static func limit(isStreaming: Bool, isInForeground: Bool = true) -> Int {
        if isStreaming { return whileStreaming }
        return isInForeground ? whileIdle : whileAway
    }
}
