import Foundation

/// What a server says about how loud a track is (ReplayGain), in decibels:
/// how far to turn it to reach the reference loudness. Navidrome reads it
/// from the file's tags and sends it as OpenSubsonic's `replayGain`; a plain
/// Subsonic server sends nothing, and neither does a file nobody scanned.
public struct ReplayGain: Hashable, Codable, Sendable {
    /// For the track on its own.
    public var trackGain: Double?
    /// For the album it is on, one number for every track, so the quiet
    /// song on a record stays quieter than the loud one.
    public var albumGain: Double?

    public init(trackGain: Double? = nil, albumGain: Double? = nil) {
        self.trackGain = trackGain
        self.albumGain = albumGain
    }

    /// Nil when the server sent the object with nothing usable in it.
    public var meaningful: ReplayGain? {
        (trackGain ?? albumGain) == nil ? nil : self
    }
}

/// Playing music at a similar loudness from track to track (1.3 F8).
///
/// **It only ever turns a track down.** The player's volume stops at full, so
/// a quiet track cannot be raised to meet a loud one; the loud one is lowered
/// to meet it. That covers what people notice, a modern master arriving
/// after an old recording, and a track whose gain is positive plays as it
/// always did.
public enum VolumeLevelling {
    public enum Mode: String, Sendable, CaseIterable {
        case off
        /// Album gain while an album plays in order, so its own dynamics are
        /// kept; track gain for a playlist, a shuffle or anything mixed.
        case automatic
    }

    /// The furthest a track is turned down, in decibels: a tag asking for
    /// more than this is a bad tag, and obeying it would sound like a fault.
    public static let floor: Double = -18

    /// The gain to use, in decibels, or nil for "leave it alone".
    public static func gain(_ gain: ReplayGain?, wholeAlbum: Bool) -> Double? {
        guard let gain else { return nil }
        let chosen = wholeAlbum ? (gain.albumGain ?? gain.trackGain) : (gain.trackGain ?? gain.albumGain)
        guard let chosen, chosen.isFinite else { return nil }
        return chosen
    }

    /// The player's volume for `item`, 0 to 1. Full for anything but music,
    /// with levelling off, or when the server said nothing.
    public static func volume(for item: PlaybackItem?, mode: Mode, wholeAlbum: Bool) -> Float {
        guard mode != .off, let item, item.id.kind == .music,
              let decibels = gain(item.replayGain, wholeAlbum: wholeAlbum) else { return 1 }
        let clamped = min(0, max(floor, decibels))
        return Float(pow(10, clamped / 20))
    }
}
