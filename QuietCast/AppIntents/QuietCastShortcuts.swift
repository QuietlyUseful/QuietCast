import AppIntents

/// Donates the phrases Siri needs to resolve a bare "play/pause/skip in
/// QuietCast" with no title named — the mechanism behind "default player" for
/// an app with no accounts and nothing else to authenticate Siri against.
struct QuietCastShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayIntent(),
            phrases: [
                "Play \(.applicationName)",
                "Resume \(.applicationName)"
            ],
            shortTitle: "Play",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PlayMediaIntent(),
            phrases: [
                "Play \(\.$item) in \(.applicationName)",
                "Listen to \(\.$item) in \(.applicationName)"
            ],
            shortTitle: "Play in QuietCast",
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: PauseIntent(),
            phrases: [
                "Pause \(.applicationName)"
            ],
            shortTitle: "Pause",
            systemImageName: "pause.fill"
        )
        AppShortcut(
            intent: SkipForwardIntent(),
            phrases: [
                "Skip forward in \(.applicationName)"
            ],
            shortTitle: "Skip Forward",
            systemImageName: "goforward"
        )
        AppShortcut(
            intent: SkipBackIntent(),
            phrases: [
                "Skip back in \(.applicationName)"
            ],
            shortTitle: "Skip Back",
            systemImageName: "gobackward"
        )
        AppShortcut(
            intent: NextTrackIntent(),
            phrases: [
                "Next in \(.applicationName)",
                "Skip to next in \(.applicationName)"
            ],
            shortTitle: "Next",
            systemImageName: "forward.end.fill"
        )
        AppShortcut(
            intent: PreviousTrackIntent(),
            phrases: [
                "Previous in \(.applicationName)"
            ],
            shortTitle: "Previous",
            systemImageName: "backward.end.fill"
        )
    }
}
