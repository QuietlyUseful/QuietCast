import Foundation

/// What the mini player says about the item playing: its title, and one line
/// under it.
///
/// **The album, not the artists, for music.** A track's artist line is every
/// credited performer, which on a cast recording or a compilation runs to a
/// dozen names, and the listener asked for the title and the album instead
/// (2026-09-26). The artists stay on the full player and the lock screen.
/// For spoken audio the chapter is more use than the author once a book is
/// playing, as it always was.
public enum MiniPlayerText {
    public static func detail(for item: PlaybackItem, chapterTitle: String?) -> String? {
        let candidates = item.kind.isSpokenWord
            ? [chapterTitle, item.subtitle]
            : [item.album, item.subtitle]
        return candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != item.title }
    }
}
