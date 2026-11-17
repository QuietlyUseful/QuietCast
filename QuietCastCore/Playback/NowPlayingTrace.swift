import Foundation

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
    private static let log = QuietLog(category: "trace")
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
}
