import Foundation

/// What the Home Screen and Lock Screen widgets draw (1.3 F6): what was being
/// listened to, written by the app and read by the widget.
///
/// **Compiled twice**, into this framework and directly into the widget
/// extension, the way the Watch's payload is: a widget is a process of its
/// own with a tight memory limit, and it needs three small structs, not the
/// player. So this file imports Foundation and names nothing else in Core.
///
/// The widget never asks a server anything. It reads this one file from the
/// group both processes share, so it draws with no signal, and nothing about
/// a listener's library leaves the phone to draw it.
///
/// **Numbers, never sentences.** "8m left" is true in the language and at the
/// moment it is drawn, so this carries seconds and the widget writes the
/// words (CLAUDE.md, a rendered relative date; text a cache keeps).
public struct WidgetSnapshot: Codable, Equatable, Sendable {

    public struct Item: Codable, Equatable, Sendable, Identifiable {
        /// "music", "audiobook" or "podcast": the saved queue this is the
        /// head of, and what a tap asks the app to carry on with.
        public var kind: String
        public var title: String
        /// Artist, author or show.
        public var subtitle: String?
        /// Seconds into the item and its length, when it keeps a place.
        /// Nil for music, which is drawn without a bar.
        public var elapsed: Double?
        public var duration: Double?
        /// The cover's file name beside the snapshot, when there is one.
        public var coverFile: String?

        public var id: String { kind }

        public init(kind: String, title: String, subtitle: String? = nil, elapsed: Double? = nil, duration: Double? = nil, coverFile: String? = nil) {
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.elapsed = elapsed
            self.duration = duration
            self.coverFile = coverFile
        }

        /// 0 to 1, or nil when there is no place to show.
        public var fraction: Double? {
            guard let elapsed, let duration, duration > 0 else { return nil }
            return min(1, max(0, elapsed / duration))
        }

        public var secondsLeft: Double? {
            guard let elapsed, let duration, duration > elapsed else { return nil }
            return duration - elapsed
        }

        /// What a tap opens: the app, carrying on with this kind's queue.
        public var url: URL { WidgetSnapshot.resumeURL(kind: kind) }
    }

    /// What can be carried on with, newest first: at most one per kind.
    public var continueListening: [Item]
    /// What is loaded in the player, and whether it is playing.
    public var nowPlaying: Item?
    public var isPlaying: Bool
    /// When this was written and how fast it was playing, so a widget can
    /// carry a playing item's bar forward by the clock instead of showing
    /// where it was when the app last wrote. Set after construction.
    public var writtenAt: Date?
    public var speed: Double?

    public init(continueListening: [Item] = [], nowPlaying: Item? = nil, isPlaying: Bool = false) {
        self.continueListening = continueListening
        self.nowPlaying = nowPlaying
        self.isPlaying = isPlaying
    }

    /// The stretch of clock time over which what is playing runs from its
    /// start to its end at the speed it was playing, or nil when nothing is
    /// playing or it keeps no place. What a self-advancing bar is drawn over.
    public var playingInterval: ClosedRange<Date>? {
        guard isPlaying, let item = nowPlaying, let elapsed = item.elapsed, let duration = item.duration,
              duration > elapsed, let writtenAt else { return nil }
        let rate = max(speed ?? 1, 0.1)
        return writtenAt.addingTimeInterval(-elapsed / rate) ... writtenAt.addingTimeInterval((duration - elapsed) / rate)
    }

    /// What the Now Playing widget shows: what is loaded, or else the last
    /// thing listened to, which is what its play button would start.
    public var headline: Item? { nowPlaying ?? continueListening.first }

    // MARK: - Where it is kept

    public static let appGroup = "group.uk.co.quietlyuseful.quietcast"
    public static let fileName = "widget-snapshot.json"
    /// The widgets' kinds, so the app can ask for exactly one to be redrawn.
    public static let continueKind = "uk.co.quietlyuseful.quietcast.widget.continue"
    public static let nowPlayingKind = "uk.co.quietlyuseful.quietcast.widget.nowplaying"

    /// The folder both processes can read, or nil when this build has no
    /// group: an unsigned build, which is what the unit tests are.
    public static var sharedDirectory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    public static func load(from directory: URL?) -> WidgetSnapshot {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return WidgetSnapshot() }
        return snapshot
    }

    /// Written whole and swapped in, so the widget never reads half a file.
    public func write(to directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }

    // MARK: - The link a tap follows

    public static let scheme = "quietcast"

    public static func resumeURL(kind: String) -> URL {
        URL(string: "\(scheme)://resume/\(kind)") ?? URL(fileURLWithPath: "/")
    }

    /// The kind a widget's link names, or nil for any other URL.
    public static func resumeKind(from url: URL) -> String? {
        guard url.scheme == scheme, url.host == "resume" else { return nil }
        let kind = url.lastPathComponent
        return ["music", "audiobook", "podcast"].contains(kind) ? kind : nil
    }
}
