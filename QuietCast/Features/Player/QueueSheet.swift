import SwiftUI
import QuietCastCore

/// Up Next, in full, editable.
///
/// The player showed the first three items and could jump to them; there was no
/// way to see the rest, reorder anything, or drop a track you did not want. The
/// RSS-era app had a queue screen, but it was bound to the engine that was
/// deleted and never drove this one — so for the whole life of the current
/// playback stack there has been no queue management at all.
///
/// It lives inside the player rather than on a tab, which is where iOS listeners
/// look for it and the only place it can show what is playing above what is
/// coming.
struct QueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let controller: PlaybackController

    /// Whether Up Next shows its drag handles.
    ///
    /// The sheet used to sit in edit mode permanently, which drew a red delete
    /// disc on every row and turned off the swipe its own footer told people
    /// to use (forensic audit V2). Now browsing is the normal state, a swipe
    /// removes, and Reorder shows the handles. Removal is a swipe action rather
    /// than `onDelete`, so edit mode has nothing to draw a disc for.
    @State private var isReordering: Bool

    init(controller: PlaybackController, isReordering: Bool = false) {
        self.controller = controller
        _isReordering = State(initialValue: isReordering)
    }

    var body: some View {
        NavigationStack {
            List {
                if let current = controller.item {
                    Section("Playing") {
                        QueueRow(
                            title: current.title,
                            subtitle: current.subtitle,
                            accent: QuietAccent(current.kind),
                            isCurrent: true,
                            artwork: current.artwork
                        )
                        .listRowBackground(QuietColours.surface)
                    }
                }

                if controller.queue.upNext.isEmpty {
                    Section {
                        Text("Nothing queued. Add something with **Play next** or **Add to queue** from any list.")
                            .font(QuietTypography.itemSubtitle)
                            .foregroundStyle(QuietColours.textSecondary)
                            .listRowBackground(QuietColours.surface)
                    }
                } else {
                    Section {
                        // `Array(enumerated())` rather than indices: the offset
                        // is what `moveUpNext` and `removeFromUpNext` speak, and
                        // deriving it here keeps the view from having to know
                        // anything about `order`. Identified by that same
                        // offset, not `entry.id` — the queue can hold the same
                        // track twice (queued from a playlist that has it
                        // twice, or "Add to queue" hit on the same song more
                        // than once), and an id-keyed `ForEach` collapses
                        // every repeat into the row already showing it, the
                        // exact fault that under-counted a playlist's own
                        // track list.
                        ForEach(Array(controller.queue.upNextSlots.enumerated()), id: \.offset) { offset, slot in
                            QueueRow(
                                title: slot.entry.title,
                                subtitle: slot.entry.subtitle,
                                accent: QuietAccent(slot.entry.id.kind),
                                isCurrent: false,
                                artwork: slot.entry.artwork
                            )
                            .listRowBackground(QuietColours.surface)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !isReordering else { return }
                                QuietHaptics.selection.play()
                                // The slot, not the offset. This list is live
                                // and rebuilds as the queue advances, so it was
                                // never as exposed as CarPlay's static template
                                // — but it is the same identifier, and one of
                                // them being safe by accident is not a reason
                                // to keep two answers.
                                Task { await controller.jumpToQueueEntry(at: slot.index) }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                    controller.removeFromUpNext(at: offset)
                                    QuietHaptics.removal.play()
                                }
                            }
                            .accessibilityAction(named: "Remove from queue") {
                                controller.removeFromUpNext(at: offset)
                            }
                        }
                        .onMove { source, destination in
                            guard let from = source.first else { return }
                            controller.moveUpNext(from: from, to: destination)
                            QuietHaptics.selection.play()
                        }
                    } header: {
                        Text("Up next")
                    } footer: {
                        Text(isReordering
                             ? "Drag the handles to reorder."
                             : "Swipe left to remove. Tap Reorder to change the order.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(QuietColours.background.ignoresSafeArea())
            .environment(\.editMode, .constant(isReordering ? .active : .inactive))
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if controller.queue.upNext.count > 1 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(isReordering ? "Finish" : "Reorder") {
                            withAnimation { isReordering.toggle() }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

struct QueueRow: View {
    @Environment(ServerStore.self) private var servers

    let title: String
    let subtitle: String?
    let accent: QuietAccent
    let isCurrent: Bool
    /// Cover art, resolved through the server that owns it. `nil` for a row with
    /// nothing to resolve — `QuietArtwork` then draws the one title-derived
    /// placeholder the whole app uses.
    var artwork: ArtworkRef = .none

    @State private var artworkURL: URL?

    var body: some View {
        HStack(spacing: QuietMetrics.Spacing.row) {
            // Covers rather than a column of identical kind symbols. A queue of
            // twelve tracks from one album drew twelve identical glyphs, which
            // is a list you cannot read down — and the cover is how anyone
            // recognises a track they queued.
            //
            // What is playing is marked by the cover's own now-playing scrim,
            // which is drawn in the cover's shape at the cover's size. This row
            // used to draw its own dimming beside the cover in a `ZStack`, and
            // that shape had no frame, so it took the row's spare width and
            // the Playing row became a wide dark box with a small cover in the
            // middle (forensic audit V1).
            QuietArtwork(
                url: artworkURL,
                title: title,
                kind: accent.kind,
                edge: QuietMetrics.Artwork.queueRow,
                cornerRadius: QuietMetrics.Radius.forArtwork(edge: QuietMetrics.Artwork.queueRow),
                isPlaying: isCurrent
            )
            .accessibilityHidden(true)
            .task(id: artworkKey) {
                artworkURL = await servers.artworkURL(for: artwork, size: 120)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(isCurrent ? accent.colour : QuietColours.textPrimary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(QuietTypography.compactItemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isCurrent ? String(localized: "Now playing, \(title)") : title)
        .accessibilityHint(isCurrent ? "" : "Skips to this.")
    }

    /// Identity for the artwork fetch, so a reused row re-resolves for its new
    /// entry rather than keeping the previous one's cover.
    private var artworkKey: String {
        switch artwork {
        case .none: "none"
        case let .url(url), let .local(url): url.absoluteString
        case let .remote(id): id.description
        }
    }
}
