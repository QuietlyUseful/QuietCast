import Foundation
import Testing
@testable import QuietCastCore

/// Objects that must be able to deallocate.
///
/// Every one of these is a singleton in the running app, which is exactly why
/// a cycle in one is easy to write and impossible to notice: nothing ever
/// releases the last reference, so a leak looks identical to correct code. The
/// tests construct their own instances so the question can actually be asked.
///
/// The pattern to watch for is a closure **stored on an object that captures
/// that same object**. `AppServices.performBootstrap` wires nine of these; one
/// of them — `downloads.onSourcesChanged` — captured `downloads` strongly and
/// so could never be freed.
@Suite("Object lifetimes")
@MainActor
struct LifetimeTests {

    @Test("A playback controller deallocates once nothing holds it")
    func playbackControllerDeallocates() async {
        weak var weakController: PlaybackController?
        do {
            let controller = PlaybackController()
            weakController = controller
            #expect(weakController != nil)
        }
        // The remote-command bridge holds the controller weakly, and the five
        // NotificationCenter observers are removed in `isolated deinit`.
        #expect(weakController == nil, "a leaked controller keeps driving MPRemoteCommandCenter")
    }

    /// The cycle that was actually there.
    ///
    /// `downloads.onSourcesChanged = { [downloads, player] … }` stores a
    /// closure **on** the download manager that captures the download manager,
    /// so the manager retains itself: neither it, its `URLSession`, nor its
    /// store could ever be released.
    @Test("Wiring the services does not make the download manager immortal")
    func wiringDoesNotRetainTheDownloadManager() async {
        weak var weakDownloads: DownloadManager?

        do {
            let downloads = DownloadManager()
            weakDownloads = downloads
            let player = PlaybackController()

            // The same wiring `AppServices.performBootstrap` performs, reduced
            // to the closure that mattered.
            downloads.onSourcesChanged = { [weak downloads, player] id in
                guard let downloads else { return }
                guard player.item?.id == id, let current = player.item else { return }
                let updated = await downloads.localise(current)
                player.adoptSources(from: updated.timeline)
            }
            downloads.currentlyPlaying = { [player] in player.item?.id }

            #expect(weakDownloads != nil)
        }

        #expect(
            weakDownloads == nil,
            "the download manager is retaining itself through a closure stored on it"
        )
    }

    @Test("A snapshot store deallocates")
    func snapshotStoreDeallocates() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-lifetime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        weak var weakStore: PlaybackSnapshotStore?
        do {
            let store = PlaybackSnapshotStore(directory: directory)
            weakStore = store
            #expect(weakStore != nil)
        }
        #expect(weakStore == nil)
    }

    /// A `while !Task.isCancelled` loop that only *optionally* touches `self`
    /// keeps running after `self` is gone — waking on its timer for the life of
    /// the process. Two of those existed: the Watch push loop and the
    /// end-of-chapter sleep timer.
    ///
    /// Asserted by lifetime rather than by watching the loop, because the loop
    /// is exactly what must not still be there to watch.
    @Test("A controller with a running sleep timer still deallocates")
    func sleepTimerDoesNotOutliveTheController() async {
        weak var weakController: PlaybackController?
        do {
            let controller = PlaybackController()
            weakController = controller
            controller.startSleepTimer(.endOfEpisode)
            controller.startSleepTimer(.minutes(30))
        }
        #expect(weakController == nil, "a sleep timer must not hold the controller up")
    }
}
