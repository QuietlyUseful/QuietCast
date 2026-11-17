import Foundation

enum PlaybackLog {
    static let engine = QuietLog(category: "playback.engine")
    static let session = QuietLog(category: "playback.session")
}
