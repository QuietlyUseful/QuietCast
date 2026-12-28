#if os(Android)
import Foundation

/// The session port's Android defaults, until phase 3's adapter answers them
/// from audio focus and the `MediaSession` (docs/android/shared-code.md §3).
public extension AudioSessionControlling {
    @MainActor func observeEvents(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) -> AnyObject? { nil }
    var phoneSetsVolume: Bool { true }
    var outputName: String? { nil }
}

/// What `PlaybackController()` is built over on Android: the bridge's engine
/// over ExoPlayer, its session, Now Playing and controls, installed once at
/// startup, as `PlatformTransfers` is for downloads.
///
/// So `PlaybackController()` means the same on both platforms, and
/// `AppServices` builds unchanged: on Apple platforms that initialiser is
/// `AVQueuePlayerEngine`'s (`AudioEngine+AVFoundation.swift`).
@MainActor
public enum PlatformPlayback {
    public struct Parts {
        public let engine: any AudioEngine
        public let session: AudioSessionControlling
        public let nowPlaying: NowPlayingPresenting
        public let remoteCommands: @MainActor (PlaybackController) -> any RemoteCommandsControlling

        public init(
            engine: any AudioEngine,
            session: AudioSessionControlling,
            nowPlaying: NowPlayingPresenting,
            remoteCommands: @escaping @MainActor (PlaybackController) -> any RemoteCommandsControlling
        ) {
            self.engine = engine
            self.session = session
            self.nowPlaying = nowPlaying
            self.remoteCommands = remoteCommands
        }
    }

    public static func install(_ make: @escaping @MainActor () -> Parts) {
        installed = make
    }

    fileprivate static var installed: (@MainActor () -> Parts)?
}

extension PlaybackController {
    /// The installed engine. A player made before the bridge installed one is
    /// a startup fault, not something to carry on silently from: there is no
    /// engine to make a sound with.
    public convenience init() {
        guard let parts = PlatformPlayback.installed?() else {
            preconditionFailure("PlaybackController() before PlatformPlayback.install: the bridge installs it in Application.onCreate")
        }
        self.init(
            engine: parts.engine,
            session: parts.session,
            nowPlaying: parts.nowPlaying,
            remoteCommands: parts.remoteCommands
        )
    }
}
#endif
