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
    /// Pushes Go to album and Go to artist on the stack the menu is in. Set
    /// by each tab's stack; a menu outside one offers neither.
    @Environment(\.quietOpenPage) private var openPage
    @Environment(AppRouter.self) private var router
    let entry: MediaEntry
    /// The page the entry is listed on, which it does not offer to go to.
    var page: MediaID?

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
    /// Removes the entry from the playlist it is listed on: set only by a
    /// playlist's own page, which knows the row's position
    /// (`EntryActionContext.editsPage`).
    var removeFromPlaylist: (() -> Void)?
    /// Rename and Delete for a playlist's own row: set by the Library's
    /// list, which hosts their prompts (`EntryActionContext.editsEntry`).
    var renamePlaylist: (() -> Void)?
    var deletePlaylist: (() -> Void)?
    /// Move up and Move down on a playlist's own row, with the row's place
    /// (`EntryActionContext.position`, `count`): the reorder VoiceOver can
    /// do; a drag does the same.
    var position: Int?
    var count: Int?
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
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

    /// Which actions this caller can carry out: the closures it passed.
    private var available: Set<EntryAction> {
        var actions: Set<EntryAction> = []
        if playNext != nil { actions.insert(.playNext) }
        if addToQueue != nil { actions.insert(.addToQueue) }
        if toggleFinished != nil { actions.formUnion([.markPlayed, .markUnplayed]) }
        if toggleFavourite != nil { actions.formUnion([.addToFavourites, .removeFromFavourites]) }
        if addToPlaylist != nil { actions.insert(.addToPlaylist) }
        if removeFromPlaylist != nil { actions.insert(.removeFromPlaylist) }
        if renamePlaylist != nil { actions.insert(.renamePlaylist) }
        if deletePlaylist != nil { actions.insert(.deletePlaylist) }
        if moveUp != nil { actions.insert(.moveUp) }
        if moveDown != nil { actions.insert(.moveDown) }
        if toggleDownload != nil { actions.formUnion([.download, .removeDownload]) }
        if openPage != nil { actions.formUnion([.goToAlbum, .goToArtist]) }
        return actions
    }

    /// What is offered, and in what order, is Core's (`MediaEntry.actions`),
    /// which Android's menu draws from too.
    private var actions: [EntryAction] {
        entry.actions(EntryActionContext(
            isDownloaded: isDownloaded,
            isFavourite: isFavourite,
            supportsFavourites: supportsFavourites,
            supportsPlaylistEditing: supportsPlaylistEditing,
            isFinished: isFinished,
            page: page,
            editsPage: removeFromPlaylist != nil,
            supportsRadio: AppServices.shared.servers.supportsRadio(for: entry.id.kind),
            editsEntry: PlaylistAdding.canEdit(entry, servers: AppServices.shared.servers),
            position: position,
            count: count,
            available: available
        ))
    }

    var body: some View {
        ForEach(actions, id: \.self) { action in
            if startsGroup(action) { Divider() }
            Button(role: action.isDestructive ? .destructive : nil) {
                perform(action)
            } label: {
                Label(action.title, systemImage: Self.symbol(for: action))
            }
        }
    }

    /// Download, and where it comes from, each set apart.
    private func startsGroup(_ action: EntryAction) -> Bool {
        switch action {
        case .download, .removeDownload, .renamePlaylist: true
        case .goToAlbum, .goToArtist: action == actions.first { $0 == .goToAlbum || $0 == .goToArtist }
        default: false
        }
    }

    private func perform(_ action: EntryAction) {
        switch action {
        case .playNext:
            QuietHaptics.toggle.play()
            playNext?()
        case .addToQueue:
            QuietHaptics.toggle.play()
            addToQueue?()
        case .markPlayed, .markUnplayed:
            QuietHaptics.toggle.play()
            toggleFinished?()
        case .addToFavourites, .removeFromFavourites:
            // The caller plays the haptic once the server has answered, so a
            // refused star is not announced as a success first.
            toggleFavourite?()
        case .addToPlaylist:
            QuietHaptics.toggle.play()
            addToPlaylist?()
        case .removeFromPlaylist:
            QuietHaptics.removal.play()
            removeFromPlaylist?()
        case .moveUp:
            QuietHaptics.selection.play()
            moveUp?()
        case .moveDown:
            QuietHaptics.selection.play()
            moveDown?()
        case .renamePlaylist:
            renamePlaylist?()
        case .deletePlaylist:
            deletePlaylist?()
        case .startRadio:
            // Core's, start to finish: what plays, and what is said when the
            // server has nothing similar (never a silent tap).
            QuietHaptics.toggle.play()
            Task {
                if case let .said(text) = await AppServices.shared.perform(.startRadio, on: entry) {
                    router.showToast(translated: text, isFailure: true)
                }
            }
        case .download, .removeDownload:
            // Haptic from `QuietDownloadFeedback`, once the outcome is known.
            toggleDownload?()
        case .goToAlbum, .goToArtist:
            guard let destination = entry.destination(for: action) else { return }
            QuietHaptics.selection.play()
            openPage?(destination)
        }
    }

    private static func symbol(for action: EntryAction) -> String {
        switch action {
        case .playNext: "text.line.first.and.arrowtriangle.forward"
        case .addToQueue: "text.append"
        case .markPlayed: "checkmark.circle"
        case .markUnplayed: "arrow.uturn.backward.circle"
        case .addToFavourites: "star"
        case .removeFromFavourites: "star.slash"
        case .addToPlaylist: "text.badge.plus"
        case .removeFromPlaylist: "minus.circle"
        case .startRadio: "dot.radiowaves.left.and.right"
        case .moveUp: "arrow.up"
        case .moveDown: "arrow.down"
        case .renamePlaylist: "pencil"
        case .deletePlaylist: "trash"
        case .download: "arrow.down.circle"
        case .removeDownload: "trash"
        case .goToAlbum: "square.stack"
        case .goToArtist: "music.mic"
        }
    }
}

/// Written out rather than `@Entry`: the macro warns that a stored closure
/// may invalidate dependents on every update, and `qc release` refuses any
/// warning. A hand-written key says the same thing without the diagnostic;
/// the closure is set once per stack, so nothing updates on it.
private struct QuietOpenPageKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: ((MediaEntry) -> Void)? = nil
}

extension EnvironmentValues {
    /// Pushes a page on this tab's stack, for a long press's Go to actions:
    /// a context menu cannot hold a `NavigationLink`, and neither can
    /// VoiceOver's actions, which are drawn from the same menu.
    var quietOpenPage: ((MediaEntry) -> Void)? {
        get { self[QuietOpenPageKey.self] }
        set { self[QuietOpenPageKey.self] = newValue }
    }
}
