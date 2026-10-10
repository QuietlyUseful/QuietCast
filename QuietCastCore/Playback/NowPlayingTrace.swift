import Foundation
import MediaPlayer
import OSLog

/// **Temporary, to find C9** (CarPlay's shuffle and repeat buttons flash on a
/// press, a track change, a pause or a play, where Spotify's do not). Revert
/// once found.
///
/// Every write QuietCast makes to anything the car reads goes through here:
/// `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter` and `CPNowPlayingTemplate`.
/// Each line carries milliseconds since launch, so a flash seen at a moment
/// can be matched to whatever was written then. Filter the Xcode console on
/// `[trace`.
///
/// **Debug builds only.** These lines carry what is playing, title and all,
/// marked public so they can be read in a console: the one thing the rest of
/// this app's logging never does. A Release build compiles every entry point
/// here to nothing, and because `note` takes an autoclosure the message is
/// not even built, so the trace can stay in the tree until C9 is closed
/// without any of it reaching TestFlight or the App Store. `qc release`
/// checks the built binary for the marker.
public enum NowPlayingTrace {
    #if DEBUG
    private static let log = Logger(subsystem: "uk.co.quietlyuseful.quietcast", category: "trace")
    private static let start = Date()
    #endif

    public static func note(_ message: @autoclosure () -> String) {
        #if DEBUG
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        let text = message()
        log.info("[trace +\(elapsed, privacy: .public)ms] \(text, privacy: .public)")
        #endif
    }

    /// Where a call came from, short enough to read in a console.
    public static func site(_ function: String, _ file: String, _ line: Int) -> String {
        let name = file.split(separator: "/").last.map(String.init) ?? file
        return "\(name):\(line) \(function)"
    }

    // MARK: - Now Playing info

    #if DEBUG
    /// The last dictionary published, to say what each publish changed.
    @MainActor private static var lastInfo: [String: Any]?
    #endif

    /// Logs a publish of `nowPlayingInfo`: every key that changed, with old and
    /// new values, and whether the artwork is a new object.
    @MainActor
    static func publishing(_ info: [String: Any]?, from site: String) {
        #if DEBUG
        defer { lastInfo = info }
        guard let info else {
            note("nowPlayingInfo = nil from \(site)")
            return
        }
        guard let old = lastInfo else {
            note("nowPlayingInfo first publish from \(site): \(describe(info))")
            return
        }
        var changes: [String] = []
        for key in Set(old.keys).union(info.keys).sorted() {
            let before = old[key].map(render) ?? "absent"
            let after = info[key].map(render) ?? "absent"
            if before != after { changes.append("\(short(key)) \(before) -> \(after)") }
        }
        note("nowPlayingInfo publish from \(site): \(changes.isEmpty ? "no changes (identical dictionary written again)" : changes.joined(separator: "; "))")
        #endif
    }

    @MainActor
    static func playbackState(_ state: MPNowPlayingPlaybackState, skipped: Bool) {
        #if DEBUG
        let name = switch state {
        case .playing: "playing"
        case .paused: "paused"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        case .unknown: "unknown"
        @unknown default: "raw \(state.rawValue)"
        }
        note("playbackState \(name)\(skipped ? " (unchanged, not written)" : " written")")
        #endif
    }

    #if DEBUG
    private static func describe(_ info: [String: Any]) -> String {
        info.keys.sorted().map { "\(short($0))=\(render(info[$0]!))" }.joined(separator: ", ")
    }

    private static func render(_ value: Any) -> String {
        if let artwork = value as? MPMediaItemArtwork {
            return "artwork#\(String(UInt(bitPattern: ObjectIdentifier(artwork).hashValue), radix: 16))"
        }
        if let number = value as? NSNumber { return number.stringValue }
        if let string = value as? String { return "\"\(string.prefix(40))\"" }
        return String(describing: value).prefix(60).description
    }

    private static func short(_ key: String) -> String {
        key.replacingOccurrences(of: "MPNowPlayingInfoProperty", with: "")
            .replacingOccurrences(of: "MPMediaItemProperty", with: "")
    }
    #endif
}
