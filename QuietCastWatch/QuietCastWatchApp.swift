import SwiftUI

@main
struct QuietCastWatchApp: App {
    @State private var coordinator = WatchSessionCoordinator()

    var body: some Scene {
        WindowGroup {
            NowPlayingView(coordinator: coordinator)
        }
    }
}
