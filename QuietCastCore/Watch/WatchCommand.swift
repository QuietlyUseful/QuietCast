import Foundation

/// A transport command sent from the Watch to the phone.
///
/// Pure Foundation, no platform import — see `WatchNowPlayingPayload`'s doc
/// comment for why this file is compiled into two targets rather than one.
///
/// Kept to exactly what the Watch's transport row offers. `seek(to:)` is
/// deliberately absent: the Watch has no interactive scrubber (a mis-drag on
/// a 41mm screen is expensive to undo), only play/pause and skip.
public enum WatchCommand: Codable, Equatable, Sendable {
    case playPause
    case skip(TimeInterval)
}
