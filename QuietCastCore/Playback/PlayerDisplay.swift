import Foundation

/// The small decisions both players' screens make about what is playing,
/// moved from iOS's `PlayerView` and `SpokenPlayerView` so Android's player
/// makes the same ones. What is drawn, and how, stays with each screen.
public enum PlayerDisplay {

    /// The sleep timer button's title: the time left while one runs, the
    /// chosen stop's name while it waits for one (End of chapter, End of
    /// book), otherwise "Timer".
    public static func sleepTitle(remaining: TimeInterval?, timer: SleepTimer?, item: PlaybackItem?) -> String {
        if let remaining { return Timecode.short(remaining) }
        if let timer { return timer.label(for: item) }
        return CoreStrings.text("Timer")
    }

    /// The repeat button's cycle: off, the whole queue, this track, off.
    public static func nextRepeatMode(after mode: RepeatMode) -> RepeatMode {
        switch mode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    /// What a screen reader says the repeat button is set to. It once read
    /// the enum's raw value, so said "off" in English in every language.
    public static func repeatDescription(_ mode: RepeatMode) -> String {
        switch mode {
        case .off: CoreStrings.text("Off")
        case .all: CoreStrings.text("Whole queue")
        case .one: CoreStrings.text("This track")
        }
    }

    /// Bookmarks belong to a whole Audiobookshelf item, and a podcast episode
    /// is not one: it is a track inside the show, which is what the item is.
    /// Offering the button there would save marks that then appeared in every
    /// other episode of the same show (`AudiobookshelfServer.bookmarks`).
    public static func offersBookmarks(for item: PlaybackItem?, capabilities: ServerCapabilities?) -> Bool {
        guard let item, item.id.subID == nil else { return false }
        return capabilities?.supportsBookmarks ?? false
    }

    // MARK: - How far through, and where it comes from

    /// "40% through": how far through the whole book, context rather than a
    /// control, beside the chapter's own scrubber.
    public static func percentThrough(_ progress: Double) -> String {
        CoreStrings.text("\(Int(saturating: progress * 100))% through")
    }

    /// "6:58:51 left" in the whole item.
    public static func timeLeft(itemTime: TimeInterval, duration: TimeInterval) -> String {
        CoreStrings.text("\(Timecode.long(max(0, duration - itemTime))) left")
    }

    /// The same two, as a screen reader says them.
    public static func progressDescription(progress: Double, itemTime: TimeInterval, duration: TimeInterval) -> String {
        CoreStrings.text("\(Int(saturating: progress * 100)) percent through, \(Timecode.long(max(0, duration - itemTime))) remaining")
    }

    /// Where the audio comes from, kept small: the server's address once put
    /// a listener's home server in every screenshot they shared (decided with
    /// the developer, 2026-09-26: one tap away, not on show).
    /// How far through a book, short enough to sit between the scrubber's
    /// two times (1.4): "30% · 5h 10m left".
    ///
    /// The line it replaces ("30% through · 5:10:22 left") was a row of its
    /// own under a scrubber that already counts in seconds. This is the
    /// same two facts at the grain a book is thought of in, made from words
    /// the catalogue already has (`formattedRemaining`, the download's
    /// percentage), so no language waits on it.
    public static func bookProgressShort(progress: Double, itemTime: TimeInterval, duration: TimeInterval) -> String {
        let percent = CoreStrings.text("\(Int(saturating: progress * 100))%")
        return "\(percent) · \(max(0, duration - itemTime).formattedRemaining)"
    }

    /// Whether the book line has anything to add to the scrubber: only when
    /// the scrubber spans a chapter. Over a whole item the two said the same
    /// thing twice, "100% through · 0:00:00 left" under "-0:00" (H5).
    public static func showsBookProgress(window: ScrubWindow?) -> Bool {
        window?.chapter != nil
    }

    public static func source(isDownloaded: Bool) -> String {
        isDownloaded ? CoreStrings.text("Downloaded") : CoreStrings.text("Streaming")
    }

    public static func streaming(from host: String) -> String {
        CoreStrings.text("Streaming from \(host)")
    }
}


/// Which buttons a car's or a notification's Now Playing carries beside play
/// and pause: none with nothing loaded, speed (and the listener's skip
/// intervals) for spoken word, shuffle and repeat for music. The phone's
/// player makes the same split for the same reason: shuffling a book is
/// meaningless, and 1.5× on an album is not what anyone wants. Moved out of
/// iOS's `CarPlayTemplates`, so Android Auto and the notification agree.
public enum NowPlayingButtonLayout: Equatable, Sendable {
    case none, spokenWord, music

    public init(_ kind: MediaKind?) {
        guard let kind else { self = .none; return }
        self = kind.isSpokenWord ? .spokenWord : .music
    }

    /// What a screen reader says for each button.
    public static func skipBackLabel(seconds: Int) -> String { CoreStrings.text("Skip back \(seconds) seconds") }
    public static func skipForwardLabel(seconds: Int) -> String { CoreStrings.text("Skip forward \(seconds) seconds") }
    public static var shuffleLabel: String { CoreStrings.text("Shuffle") }
    public static var repeatLabel: String { CoreStrings.text("Repeat") }
    public static var speedLabel: String { CoreStrings.text("Playback speed") }
}

/// What a media session shows of the queue and the clock: the queue in the
/// order it plays, where it has got to, and the scrubber's window, a book's
/// chapter where it has them (`PlaybackItem.scrubWindow`), as CarPlay and
/// the lock screen are given on iOS. Android's session reads it rather than
/// its player's own files: a book in parts showed the part's clock, and the
/// car's Up Next listed files rather than the queue.
public struct NowPlayingTimeline: Equatable, Sendable {
    public struct Slot: Equatable, Sendable {
        /// The entry's index in `PlaybackQueue.entries`, which
        /// `PlaybackController.jumpToQueueEntry(at:)` takes: a queue can hold
        /// the same track twice, so only an index names a position.
        public let index: Int
        public let entry: MediaEntry
    }

    public let slots: [Slot]
    /// Where `slots` has got to.
    public let current: Int
    /// Into the window, and the window's length.
    public let elapsed: TimeInterval
    public let length: TimeInterval
    /// Zero while paused, so a reader extrapolating the clock stops with it.
    public let rate: Double

    /// Nil with nothing loaded.
    @MainActor
    public init?(controller: PlaybackController) {
        guard let item = controller.item else { return nil }
        let queue = controller.queue
        var slots = queue.order.indices.map { Slot(index: queue.order[$0], entry: queue.entries[queue.order[$0]]) }
        var current = min(max(queue.position, 0), max(slots.count - 1, 0))
        if slots.isEmpty {
            // Loaded with no queue around it: the item alone.
            slots = [Slot(index: 0, entry: MediaEntry(id: item.id, role: item.id.kind.offlineRole, title: item.title, subtitle: item.subtitle, artwork: item.artwork))]
            current = 0
        }
        self.slots = slots
        self.current = current
        let window = item.scrubWindow(at: controller.itemTime, duration: controller.duration)
        elapsed = window.elapsed(at: controller.itemTime)
        length = window.length
        rate = controller.isPlaying ? controller.speed.rawValue : 0
    }
}
