import Foundation

/// The audio engine port (docs/android/shared-code.md §3): the player
/// `PlaybackController` drives. `AVQueuePlayer` on Apple platforms
/// (`AudioEngine+AVFoundation.swift`); Media3's `ExoPlayer` on Android
/// (phase 3).
///
/// **Shaped like a queue player on purpose**, because the controller's
/// hardest-won rules are about one: the next file is inserted behind the one
/// playing so a boundary is gapless; the end of a file is matched against the
/// file the controller handed over, never against what the player says is
/// current (`PlaybackController.queuedPlayerItem`); a file that will not open
/// is told apart from one that finished. An engine keeps those facts true by
/// keeping the same shape.
///
/// Main actor throughout, and every event is delivered on it: the engine,
/// not the controller, owns the hop from whatever thread the platform called
/// back on (CLAUDE.md, `assumeIsolated`).
@MainActor
public protocol AudioEngine: AnyObject {
    /// Who hears about the engine's events. Held weakly.
    var delegate: (any AudioEngineDelegate)? { get set }

    /// A file to play, not yet queued. On Apple platforms through
    /// `PinnedStream`, so a pinned server's certificate is honoured.
    func makeItem(url: URL) -> any AudioEngineItem
    /// Puts `item` at the back of the queue.
    func append(_ item: any AudioEngineItem)
    func remove(_ item: any AudioEngineItem)
    func removeAll()
    /// What the engine says is playing. **Not trustworthy at a boundary**: see
    /// `PlaybackController.queuedPlayerItem`.
    var currentItem: (any AudioEngineItem)? { get }
    /// Seconds into the current item, or `nil` when there is none to read.
    var currentTime: TimeInterval? { get }
    /// Seeks the current item, within half a second either way. `completion`
    /// runs on the main actor, also for a seek a later one overtook.
    func seek(to seconds: TimeInterval, completion: @escaping @MainActor () -> Void)
    /// 0 is paused. Setting it starts playback at that speed.
    var rate: Float { get set }
    func pause()
    /// 0…1, for the sleep timer's fade only.
    var volume: Float { get set }
    /// What the engine is doing, which is not what it was asked to do. For the
    /// audibility check.
    var control: AudioEngineControl { get }

    /// Watches `item` (the file playing) for its failure and for its buffer
    /// recovering, and stops watching whatever it watched before.
    func watch(_ item: (any AudioEngineItem)?)

    /// Throws the platform's player away and makes a new one, empty.
    ///
    /// **A player does not survive the audio service that made it.** When
    /// iOS restarts that service, every player object in the process is
    /// orphaned: it accepts items and a rate, reports no error, and never
    /// plays again. Loading the file again into the same object is loading it
    /// into nothing (§3.98: a phone that played nothing for an afternoon,
    /// downloaded or not, until the app was closed). Apple's instruction is
    /// to dispose of such objects and create new ones; this is that.
    func rebuild()
}

public extension AudioEngine {
    /// An engine whose player cannot be orphaned has nothing to rebuild.
    func rebuild() {}
}

/// One file the engine was handed. **Compared by identity**: `===` against the
/// one the controller holds is how a stale event is told from a current one.
@MainActor
public protocol AudioEngineItem: AnyObject {
    var engineStatus: AudioEngineItemStatus { get }
    /// Seconds played into this item, or `nil` when unreadable.
    var playedSeconds: TimeInterval? { get }
}

public enum AudioEngineItemStatus: Sendable, Equatable {
    case unknown
    /// Opened, and its header read: it had a real chance to play.
    case ready
    case failed
}

public enum AudioEngineControl: Sendable, Equatable {
    case playing
    case paused
    /// Asked to play and not playing, with the engine's reason.
    case waiting(String)
}

/// What an engine reports. Every call is on the main actor.
@MainActor
public protocol AudioEngineDelegate: AnyObject {
    /// About every 0.2 seconds while playing: seconds into the current item.
    func engine(_ engine: any AudioEngine, tickedAt seconds: TimeInterval)
    /// About every 10 seconds while playing: time to record a durable position.
    func engineDurableTick(_ engine: any AudioEngine)
    /// `item` played to its end. The engine may or may not have moved its
    /// `currentItem` on yet.
    func engine(_ engine: any AudioEngine, itemEnded item: any AudioEngineItem)
    /// `item` stopped, or would not start. `reason` is safe to log.
    func engine(_ engine: any AudioEngine, itemFailed item: any AudioEngineItem, reason: String)
    /// `item` ran out of buffer.
    func engine(_ engine: any AudioEngine, itemStalled item: any AudioEngineItem)
    /// The watched item can play on again.
    func engine(_ engine: any AudioEngine, itemRecovered item: any AudioEngineItem)
    /// `currentItem` changed, by the engine's own doing or the controller's.
    func engineCurrentItemChanged(_ engine: any AudioEngine)
    /// The platform's audio service went away under the engine, and the
    /// item it held failed **for that reason and no other**. Never reported
    /// as `itemFailed`: the file is not at fault, and the one time it was
    /// taken for a file's failure a good download was deleted for it (§3.98).
    func engineLostMediaServices(_ engine: any AudioEngine)
}
