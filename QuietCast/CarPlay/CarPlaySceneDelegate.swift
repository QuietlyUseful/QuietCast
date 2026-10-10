import Foundation
import UIKit
import QuietCastCore

#if canImport(CarPlay)
import CarPlay

/// The CarPlay scene's entry point.
///
/// Holds no state of its own beyond the coordinator: everything it shows comes
/// from `AppServices`, the same stores the phone's window uses. The scene can
/// connect with the app never having been opened — a phone that went straight
/// into a cradle — so nothing here may assume a SwiftUI view has run.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var coordinator: CarPlayCoordinator?
    /// Held so a disconnect can stop it. It used to be launched and dropped,
    /// so an unplug during a slow start left it running against a scene that
    /// had gone. See `CarPlayCoordinator.isStopped`.
    private var startTask: Task<Void, Never>?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        let coordinator = CarPlayCoordinator(interfaceController: interfaceController)
        self.coordinator = coordinator
        // Auto-resume is triggered from inside `start()`, immediately after the
        // root template is up and `bootstrap()` has run — not from here after
        // `start()` returns. Waiting for the whole of `start()` meant the audio
        // waited on every browse request the tabs needed, which is the wrong way
        // round: the driver wants the sound, and can wait for the lists.
        //
        // It still must not run before the root is set — pushing Now Playing
        // over an interface controller with no root is how CarPlay ends up with
        // a screen you cannot back out of — which is why it lives at a specific
        // point in `start()` rather than in a task of its own here.
        startTask = Task { await coordinator.start() }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        // Only the CarPlay presentation goes. Playback continues — pulling into
        // a driveway mid-chapter should not stop the audio.
        //
        // `stop()` before releasing it, not instead of: the coordinator
        // registered itself with `CPNowPlayingTemplate.shared`, which is
        // process-wide, so dropping the last reference here is not on its own
        // enough to get rid of it. See `CarPlayCoordinator.stop()`.
        startTask?.cancel()
        startTask = nil
        coordinator?.stop()
        coordinator = nil
    }
}
#else
final class CarPlaySceneDelegate: UIResponder {}
#endif
