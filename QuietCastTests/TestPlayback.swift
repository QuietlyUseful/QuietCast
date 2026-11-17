import Foundation
@testable import QuietCastCore

/// `PlaybackController()` for a test that needs a player but no sound.
///
/// On Apple platforms that is the real `AVQueuePlayer` engine, as the tests
/// have always had. On Android `PlaybackController()` is whatever the app
/// installed at startup (`PlatformPlayback`), and a test process has no app:
/// it stopped the whole Android run at the first test that made one, which
/// was every run from phase 5 on (found 19 Oct 2026). There, the port tests'
/// stand-ins are installed first.
@MainActor
enum TestPlayback {
    static func controller() -> PlaybackController {
        #if os(Android)
        PlatformPlayback.install {
            .init(
                engine: AudioEnginePortTests.FakeEngine(),
                session: AudioEnginePortTests.FakeSession(),
                nowPlaying: AudioEnginePortTests.SilentNowPlaying(),
                remoteCommands: { _ in AudioEnginePortTests.FakeRemoteCommands() }
            )
        }
        #endif
        return PlaybackController()
    }
}
