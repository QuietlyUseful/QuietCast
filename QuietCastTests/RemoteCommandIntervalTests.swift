import Foundation
import MediaPlayer
import Testing
@testable import QuietCastCore

/// The skip intervals the lock screen, CarPlay and headphone controls use.
///
/// **The fault.** `RemoteCommandBridge.configure(for:)` hard-coded them, 15 back
/// and 30 forward for a podcast, 30 either way for a book, and the skip handlers
/// then move by whatever interval the system reports back. So the in-app buttons
/// followed Settings → Listening and every other surface ignored it: set 10 back
/// and 45 forward, and the lock screen, the car's Now Playing and AirPods still
/// jumped 15 and 30. `ListeningSettings`' own comment said the lock screen was
/// the part that did follow it.
@Suite("Lock-screen skip intervals follow the listener's settings", .serialized)
@MainActor
struct RemoteCommandIntervalTests {

    /// Held by the suite: the bridge keeps only a weak reference to it.
    private let controller = PlaybackController()

    @Test("A podcast's skip buttons use the listener's intervals")
    func podcastUsesSettings() {
        let bridge = RemoteCommandBridge(controller: controller)
        bridge.configure(for: .podcast, skipBack: 10, skipForward: 45)

        let centre = MPRemoteCommandCenter.shared()
        #expect(centre.skipBackwardCommand.preferredIntervals == [10])
        #expect(centre.skipForwardCommand.preferredIntervals == [45])
    }

    @Test("A book's skip buttons use the listener's intervals")
    func bookUsesSettings() {
        let bridge = RemoteCommandBridge(controller: controller)
        bridge.configure(for: .audiobook, skipBack: 20, skipForward: 60)

        let centre = MPRemoteCommandCenter.shared()
        #expect(centre.skipBackwardCommand.preferredIntervals == [20])
        #expect(centre.skipForwardCommand.preferredIntervals == [60])
    }

    @Test("Music has track transport, not skips")
    func musicHasNoSkips() {
        let bridge = RemoteCommandBridge(controller: controller)
        bridge.configure(for: .music, skipBack: 20, skipForward: 60)

        let centre = MPRemoteCommandCenter.shared()
        #expect(!centre.skipBackwardCommand.isEnabled)
        #expect(centre.nextTrackCommand.isEnabled)
    }
}
