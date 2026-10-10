import SwiftUI
import QuietCastCore

/// The title and the line under it, in both players, and where they lead.
///
/// One line each that scrolls, rather than a title free to wrap: a three line
/// title would take its space from the cover (see `QuietMarquee.maxWidth`).
/// The two players drew this block twice, identically; it is one view now
/// because it does more than draw.
///
/// **One target for both lines.** The first version made each line its own
/// button and grew each to 44 points away from the other. The lower one grew
/// into the "Streaming" line under it, which takes taps of its own, and in the
/// audiobook player, where the rows sit closer, a tap on the author landed on
/// "Streaming" instead (the UI test caught it). Together the two lines are a
/// target 44 points tall with nothing to take from anything. With one place to
/// go, a tap goes there; with two, a tap offers them, as the album page's menu
/// offers "Go to artist". Either way the player is put away and the page opens
/// in the Library, the way "Playing from" already worked.
struct PlayerTitles: View {
    @Environment(AppRouter.self) private var router
    let item: PlaybackItem
    let links: PlayerLinks

    private var destinations: [MediaEntry] {
        [links.title, links.subtitle].compactMap { $0 }
    }

    var body: some View {
        switch destinations.count {
        case 0:
            lines
        case 1:
            Button {
                open(destinations[0])
            } label: {
                lines
            }
            .buttonStyle(.quietPressRow)
            .quietMinimumTarget()
            .accessibilityHint(hint(for: destinations[0]))
        default:
            Menu {
                ForEach(Array(destinations.enumerated()), id: \.offset) { _, destination in
                    Button {
                        open(destination)
                    } label: {
                        Label {
                            goTo(destination)
                        } icon: {
                            Image(systemName: symbol(for: destination))
                        }
                    }
                }
            } label: {
                lines
            }
            .buttonStyle(.quietPressRow)
            .quietMinimumTarget()
        }
    }

    private var lines: some View {
        VStack(spacing: 4) {
            QuietMarquee(
                text: item.title,
                font: QuietTypography.subtitle,
                alignment: .center,
                maxWidth: QuietMetrics.screenWidth - 48
            )
            if let subtitle = item.subtitle {
                QuietMarquee(
                    text: subtitle,
                    font: QuietTypography.itemSubtitle,
                    colour: QuietColours.textSecondary,
                    alignment: .center,
                    maxWidth: QuietMetrics.screenWidth - 48
                )
            }
        }
    }

    private func open(_ destination: MediaEntry) {
        QuietHaptics.selection.play()
        router.open(destination)
    }

    private func goTo(_ destination: MediaEntry) -> Text {
        switch destination.role {
        case .album: Text("Go to album")
        case .artist: Text("Go to artist")
        case .book: Text("Go to book")
        case .author: Text("Go to author")
        case .podcast: Text("Go to show")
        // Never produced by `PlayerLinks`; its name, if it ever is.
        case .track, .playlist, .episode, .series: Text(verbatim: destination.title)
        }
    }

    private func symbol(for destination: MediaEntry) -> String {
        switch destination.role {
        case .album: "square.stack"
        case .artist: "music.mic"
        case .book: "book.closed"
        case .author: "person"
        case .podcast: "headphones"
        case .track, .playlist, .episode, .series: "arrow.forward"
        }
    }

    private func hint(for destination: MediaEntry) -> Text {
        switch destination.role {
        case .album: Text("Opens the album.")
        case .artist: Text("Opens the artist.")
        case .book: Text("Opens the book.")
        case .author: Text("Opens the author.")
        case .podcast: Text("Opens the show.")
        case .track, .playlist, .episode, .series: Text("Opens it.")
        }
    }
}
