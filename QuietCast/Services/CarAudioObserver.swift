import AVFoundation
import Foundation
import QuietCastCore
import os

/// Notices when the phone has been connected to something that is probably a
/// car, and asks `AppServices` to pick up where the listener left off.
///
/// The decision — whether to play, cue silently, or stand aside — is
/// `ResumeRule`'s, in Core and tested, and it is the same decision the CarPlay
/// scene's own connection goes through. This file only recognises the *signal*,
/// which is the part that cannot be tested without a car.
///
/// Two routes in, deliberately sharing one exit:
///
/// - **CarPlay**, via the scene connecting. Unambiguous.
/// - **A Bluetooth audio route appearing**, which is how a car stereo without
///   CarPlay shows up. iOS reports a kitchen speaker and most headphones
///   identically, so this is a guess — and `ResumeTrigger.bluetoothAudio`
///   answers that by requiring a much more recent listen before anything starts
///   on its own.
///
/// **Neither of these is what starts audio when the phone is in a pocket and
/// the app is not running, and for a long time this comment said one was.**
/// A CarPlay scene connects when the driver opens QuietCast on the car's
/// screen, not when the car connects. A route change reaches only a process
/// that is running, and once playback stops the app is suspended like any
/// other. So both work with the app alive and on show, and neither from a
/// pocket.
///
/// What does arrive there is the car's own "play", a remote command iOS wakes
/// or launches the last app that was playing to deliver. That is answered in
/// Core, with no observer and no scene: `PlaybackController.remotePlay()` and
/// `AppServices.wireRemotePlay()`. state-of-the-app.md §3.92.
@MainActor
final class CarAudioObserver {

    private let services: AppServices
    /// `nonisolated(unsafe)` because `deinit` on a `@MainActor` class is not
    /// isolated and cannot reach main-actor state. It is safe in fact: written
    /// exactly once from `start()` on the main actor, read exactly once in
    /// `deinit`, and `removeObserver` is itself thread-safe. The alternative —
    /// dropping the cleanup because this instance happens to live as long as the
    /// process — would be a leak waiting for someone to create a second one.
    private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    private static let log = Logger(
        subsystem: "uk.co.quietlyuseful.quietcast",
        category: "playback.session"
    )

    init(services: AppServices) {
        self.services = services
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // The reason is read off the notification before hopping isolation:
            // the notification itself is not `Sendable`, and the value is.
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                self?.handle(reason: reason)
            }
        }
    }

    private func handle(reason: AVAudioSession.RouteChangeReason?) {
        // Only a *new* device appearing. `.oldDeviceUnavailable` is unplugging,
        // `.categoryChange` fires constantly as this app configures its own
        // session — reacting to that would make the app resume itself every time
        // it started playing anything.
        guard reason == .newDeviceAvailable else { return }
        guard let trigger = Self.trigger(for: AVAudioSession.sharedInstance().currentRoute) else {
            return
        }
        Task { await services.resume(for: trigger) }
    }

    /// What, if anything, the current output route says about being in a car.
    ///
    /// `nonisolated` and taking the route as a parameter so it can be reasoned
    /// about — and, in principle, exercised — without an audio session.
    nonisolated static func trigger(for route: AVAudioSessionRouteDescription) -> ResumeTrigger? {
        for output in route.outputs {
            switch output.portType {
            case .carAudio:
                // iOS uses this for CarPlay and for some wired car connections.
                return .carConnected
            case .bluetoothA2DP:
                return .bluetoothAudio
            default:
                continue
            }
        }
        return nil
    }
}
