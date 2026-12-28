import Foundation

/// The audio session, behind a protocol so `PlaybackController` can be tested
/// without one — activating a real session in a unit test either fails or
/// interferes with whatever else is playing on the machine.
public protocol AudioSessionControlling: Sendable {
    /// Configures and activates the session, returning once it is active.
    ///
    /// `async` so the work can leave the main thread: activation can block
    /// for as long as the system takes to hand over the route, and Xcode
    /// reports it as a hang risk when it runs on the main thread (forensic
    /// audit G9). Callers await it **before** setting a rate, so sound never
    /// starts ahead of its session.
    func activate(forSpokenWord: Bool) async throws
    func deactivate() throws

    /// Whether **another app** is playing audio right now.
    ///
    /// Asked before anything starts on its own. Auto-resume used to ask only
    /// whether *this* app was playing, which is a different question with the
    /// same shape: a driver got into a car with a video app already going, the
    /// CarPlay scene came up, and QuietCast took the session and started
    /// something of its own choosing over the top of it.
    ///
    /// Defaulted to `false` so a test double is unaffected — the doubles in this
    /// project exist to keep a real session out of a unit test, and none of them
    /// has an opinion about other apps.
    var isOtherAudioPlaying: Bool { get }

    /// A one-line description of the live session and its output route, for
    /// the log. Never branched on — it exists so a device log can say what the
    /// system actually thought was going on.
    ///
    /// Defaulted for the same reason as `isOtherAudioPlaying`: a test double
    /// has no session to describe.
    var stateDescription: String { get }

    /// Calls `handle` for each interruption and route change until the
    /// returned token is released. On Apple platforms, `AVAudioSession`'s
    /// notifications (`AudioSessionEvents`); a test double gets those too
    /// unless it answers itself, which is how the interruption tests drive a
    /// controller with no real session.
    @MainActor func observeEvents(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) -> AnyObject?

    /// Whether the phone's volume is the volume the listener hears: false
    /// through CarPlay, which sets its own. Read again on every route change.
    var phoneSetsVolume: Bool { get }

    /// What the audio is coming out of, when it is not the phone itself:
    /// headphones, a speaker, a car, by the name the system gives it. `nil`
    /// for the phone's own speaker. Read again on every route change, with
    /// `phoneSetsVolume`, and never from a view.
    var outputName: String? { get }
}

/// Something that happened to the session without this app asking.
public enum AudioSessionEvent: Sendable, Equatable {
    /// A phone call, Siri, another app's alert: the session was taken away.
    case interruptionBegan
    /// It came back. `shouldResume` is the system's own opinion.
    case interruptionEnded(shouldResume: Bool)
    /// The output changed. `deviceLost`: the one in use went away, a car's
    /// Bluetooth out of range or headphones unplugged.
    case routeChanged(deviceLost: Bool)
    /// The system's audio service restarted. Everything handed to it,
    /// the session and whatever the player was holding, is gone.
    case mediaServicesReset
}

public extension AudioSessionControlling {
    var isOtherAudioPlaying: Bool { false }
    var stateDescription: String { "no session" }
}

/// Publishes to the lock screen, Control Centre and CarPlay.
public protocol NowPlayingPresenting: Sendable {
    @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double)
    @MainActor func clear()

    /// Supplies a way to turn an opaque `.remote` cover reference into a URL.
    ///
    /// Defaulted to a no-op so a test double is unaffected, but **not optional
    /// in practice**: without it `.remote` is a dead end here, and `.remote` is
    /// exactly what a downloaded item ends up carrying.
    @MainActor func setArtworkResolver(_ resolve: (@Sendable (ArtworkRef) async -> URL?)?)

    /// Hands the cover over again, for a screen that has only just arrived.
    /// See `NowPlayingPresenter.republishArtwork()`.
    @MainActor func republishArtwork()
}

public extension NowPlayingPresenting {
    @MainActor func setArtworkResolver(_ resolve: (@Sendable (ArtworkRef) async -> URL?)?) {}

    /// Nothing to hand over, for a test double.
    @MainActor func republishArtwork() {}

    /// With the listener's chosen speed as well. Defaulted to the plain
    /// update so a test double is unaffected.
    @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double, defaultRate: Double) {
        update(item: item, itemTime: itemTime, duration: duration, rate: rate)
    }
}


/// The lock screen's, Control Centre's and the car's transport buttons.
/// `RemoteCommandBridge` on Apple platforms (`MPRemoteCommandCenter`); a
/// `MediaSession` on Android (phase 3).
@MainActor
public protocol RemoteCommandsControlling: AnyObject {
    /// Installs the handlers. Called once, by the controller that owns this.
    func activate()
    /// The skip intervals and which buttons show, for what is playing.
    func configure(for kind: MediaKind?, skipBack: TimeInterval, skipForward: TimeInterval)
    /// Shuffle and repeat as the buttons should show them. `site` is who
    /// asked, for `NowPlayingTrace`.
    func syncModes(shuffled: Bool, repeatMode: RepeatMode, site: String)
}

public extension RemoteCommandsControlling {
    /// Not a requirement, and a different shape from the one that is, so a
    /// call through the protocol cannot resolve back to itself.
    func syncModes(shuffled: Bool, repeatMode: RepeatMode, caller: String = #function, file: String = #fileID, line: Int = #line) {
        syncModes(shuffled: shuffled, repeatMode: repeatMode, site: NowPlayingTrace.site(caller, file, line))
    }
}
