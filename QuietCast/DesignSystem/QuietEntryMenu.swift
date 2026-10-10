import SwiftUI
import QuietCastCore

/// The long-press menu for anything in a library, shelf or track list.
///
/// One definition, used by Library, Home and collection detail, because a
/// context menu that offers different things on each screen is worse than one
/// that offers less. Before this, long-pressing anywhere in the app offered
/// exactly one action — Download — while Spotify and Apple Music offer play
/// next, queue, favourite and navigation from the same gesture.
///
/// Every action here is optional. A caller passes only the closures it can
/// honour, and an entry only offers what makes sense for it: a podcast *show*
/// has no audio to queue, and "download this show" means an unbounded number of
/// episodes, which nobody means.
struct QuietEntryMenu: View {
    let entry: MediaEntry

    var isDownloaded: Bool = false
    var isFavourite: Bool = false
    /// Whether the server backing this entry can store favourites at all.
    var supportsFavourites: Bool = false
    /// Whether the server backing this entry can create or edit playlists —
    /// Navidrome only, and only for a track, never for a whole album or show.
    var supportsPlaylistEditing: Bool = false

    /// Whether this entry has been played to the end.
    var isFinished: Bool = false

    var playNext: (() -> Void)?
    var addToQueue: (() -> Void)?
    var toggleFavourite: (() -> Void)?
    var addToPlaylist: (() -> Void)?
    var toggleDownload: (() -> Void)?
    /// Marks the entry played or unplayed **without playing it**.
    ///
    /// `ProgressCoordinator.setFinished` existed for exactly this and had no
    /// callers at all. The only way to mark anything played was the button
    /// inside the spoken player — which means opening the thing you had decided
    /// not to listen to, in order to say you were not going to listen to it.
    /// Its own doc comment names the case: an episode you skipped should not sit
    /// in Continue listening for ever.
    var toggleFinished: (() -> Void)?

    var body: some View {
        // Queueing needs something to queue. A show or an author is a container.
        if entry.isPlayable {
            if let playNext {
                Button {
                    QuietHaptics.toggle.play()
                    playNext()
                } label: {
                    Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
            }

            if let addToQueue {
                Button {
                    QuietHaptics.toggle.play()
                    addToQueue()
                } label: {
                    Label("Add to queue", systemImage: "text.append")
                }
            }
        }

        // Only for things with a position to clear. Marking an album played is
        // meaningless — Navidrome does not track positions for music — and
        // offering it would be a menu item that silently does nothing.
        if entry.isPlayable, entry.id.kind.resumesPosition, let toggleFinished {
            Button {
                QuietHaptics.toggle.play()
                toggleFinished()
            } label: {
                Label(
                    isFinished ? "Mark as unplayed" : "Mark as played",
                    systemImage: isFinished ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }
        }

        if supportsFavourites, let toggleFavourite {
            Button {
                // The caller plays the haptic once the server has answered,
                // so a refused star is not announced as a success first.
                toggleFavourite()
            } label: {
                Label(
                    isFavourite ? "Remove from favourites" : "Add to favourites",
                    systemImage: isFavourite ? "star.slash" : "star"
                )
            }
        }

        // Only a track, and only when the server can honour it — a playlist
        // holds tracks, not albums or podcast episodes, and Audiobookshelf has
        // no editable playlists at all.
        if entry.role == .track, supportsPlaylistEditing, let addToPlaylist {
            Button {
                QuietHaptics.toggle.play()
                addToPlaylist()
            } label: {
                Label("Add to playlist", systemImage: "text.badge.plus")
            }
        }

        // A playlist is a bounded, curated container exactly like an album —
        // "download this playlist" is the plainest, most expected batch
        // download in the whole app, and it was missing here even though the
        // handler underneath (`toggleDownload`, per screen) already knew how
        // to download any container's children. A show, an artist, an author
        // or a series stay excluded on purpose: each can hold far more than
        // anyone downloading it would have meant.
        if let toggleDownload, entry.isPlayable || entry.role == .album || entry.role == .playlist {
            Divider()
            Button(role: isDownloaded ? .destructive : nil) {
                // Haptic from `QuietDownloadFeedback`, once the outcome is known.
                toggleDownload()
            } label: {
                Label(
                    isDownloaded ? "Remove download" : "Download",
                    systemImage: isDownloaded ? "trash" : "arrow.down.circle"
                )
            }
        }
    }
}
