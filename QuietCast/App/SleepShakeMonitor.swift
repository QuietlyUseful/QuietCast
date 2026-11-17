import CoreMotion
import Foundation
import QuietCastCore
import UIKit

/// Listens for a shake while the sleep timer fades, and gives ten more
/// minutes for one (1.3 F5).
///
/// The accelerometer runs **only during the fade**, the timer's last thirty
/// seconds: that is the one moment a shake means anything, and it keeps the
/// sensor off for the hours either side of it. What counts as a shake, and
/// what one does, are Core's (`ShakeRecogniser`,
/// `PlaybackController.extendSleepTimer`); this only fetches the numbers.
/// The raw accelerometer asks the listener for no permission.
///
/// Held by the app, not a view: the phone is face down on a bedside table
/// when this matters, and the app is alive because it is playing.
@MainActor
final class SleepShakeMonitor {
    private let services: AppServices
    private let motion = CMMotionManager()
    private let queue = OperationQueue()
    private var recogniser = ShakeRecogniser()

    init(services: AppServices) {
        self.services = services
        queue.maxConcurrentOperationCount = 1
    }

    func start() {
        observe()
    }

    /// Re-armed each time either thing it reads changes: the fade starting
    /// or ending, or the setting.
    private func observe() {
        let wanted = withObservationTracking {
            services.player.isSleepFading && services.listening.shakeExtendsSleep
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        wanted ? listen() : stopListening()
    }

    private func listen() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        recogniser = ShakeRecogniser()
        motion.accelerometerUpdateInterval = 1.0 / 30.0
        motion.startAccelerometerUpdates(to: queue, withHandler: Self.handler(for: self))
    }

    private func stopListening() {
        guard motion.isAccelerometerActive else { return }
        motion.stopAccelerometerUpdates()
    }

    /// Made in a `nonisolated` function on purpose. CoreMotion calls this on
    /// its own queue, and a closure written inside a main-actor method is
    /// main-actor isolated and traps when called from anywhere else
    /// (CLAUDE.md, the `MPMediaItemArtwork` handler).
    private nonisolated static func handler(for monitor: SleepShakeMonitor) -> CMAccelerometerHandler {
        { [weak monitor] data, _ in
            guard let data else { return }
            let reading = (data.acceleration.x, data.acceleration.y, data.acceleration.z, data.timestamp)
            Task { @MainActor in monitor?.take(reading) }
        }
    }

    private func take(_ reading: (x: Double, y: Double, z: Double, time: TimeInterval)) {
        guard recogniser.feed(x: reading.x, y: reading.y, z: reading.z, at: reading.time) else { return }
        guard services.player.extendSleepTimer() else { return }
        // Felt, not seen: the screen is off or face down.
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
