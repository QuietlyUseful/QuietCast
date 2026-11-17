import SwiftUI
import QuietCastCore

/// Picks which playlist a track should join, or starts a new one for it.
///
/// Every write here goes straight to the server — `MediaServer.addToPlaylist`
/// and `createPlaylist` — so a playlist built or extended from QuietCast is
/// the same playlist Navidrome's own clients and every other Subsonic app see,
/// not a local list that only this app knows about.
struct AddToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    let track: MediaEntry

    @State private var playlists: [MediaEntry] = []
    @State private var isLoading = true
    @State private var error: ServerError?
    /// The playlist a tap is currently in flight for, so a second tap on a
    /// different row while one add is still running cannot fire a second
    /// request or dismiss on the wrong result.
    @State private var workingPlaylistID: MediaID?
    @State private var isNamingNewPlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        newPlaylistName = ""
                        isNamingNewPlaylist = true
                    } label: {
                        Label("New Playlist", systemImage: "plus.circle")
                    }
                    .disabled(workingPlaylistID != nil)
                }

                if isLoading {
                    QuietSkeletonList(count: 4, showsArtwork: true)
                        .quietSkeleton("Loading playlists")
                } else if let error {
                    ContentUnavailableView {
                        Label("Couldn't load playlists", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(ServerErrorText.message(for: error))
                    } actions: {
                        Button("Try again") { Task { await load() } }
                    }
                } else if playlists.isEmpty {
                    ContentUnavailableView(
                        "No playlists yet",
                        systemImage: "music.note.list",
                        description: Text("Start one with the button above.")
                    )
                } else {
                    Section("Your playlists") {
                        ForEach(playlists) { playlist in
                            Button {
                                add(to: playlist)
                            } label: {
                                PlaylistRow(
                                    playlist: playlist,
                                    isWorking: workingPlaylistID == playlist.id
                                )
                            }
                            .disabled(workingPlaylistID != nil)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle(PlaylistAdding.title(for: track))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await load() }
            .alert("New Playlist", isPresented: $isNamingNewPlaylist) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { createAndAdd() }
                    .disabled(trimmedNewPlaylistName.isEmpty)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var trimmedNewPlaylistName: String {
        PlaylistAdding.trimmedName(newPlaylistName)
    }

    /// Which playlists, and what adding does, are Core's
    /// (`AppServices.playlists(accepting:)`, `add(_:to:)`), which Android's
    /// sheet uses too.
    private func load() async {
        do {
            playlists = try await AppServices.shared.playlists(accepting: track)
            error = nil
        } catch let serverError as ServerError {
            error = serverError
        } catch {
            self.error = .network(detail: error.localizedDescription)
        }
        isLoading = false
    }

    private func add(to playlist: MediaEntry) {
        guard workingPlaylistID == nil else { return }
        workingPlaylistID = playlist.id
        Task {
            let outcome = await AppServices.shared.add(track, to: playlist)
            finish(outcome)
            if !outcome.added { workingPlaylistID = nil }
        }
    }

    private func createAndAdd() {
        let name = newPlaylistName
        guard !PlaylistAdding.trimmedName(name).isEmpty else { return }
        newPlaylistName = ""
        Task { finish(await AppServices.shared.add(track, toNewPlaylistNamed: name)) }
    }

    private func finish(_ outcome: PlaylistAdding.Outcome) {
        router.showToast(translated: outcome.message, isFailure: !outcome.added)
        guard outcome.added else { return }
        QuietHaptics.toggle.play()
        dismiss()
    }
}

private struct PlaylistRow: View {
    @Environment(ServerStore.self) private var servers

    let playlist: MediaEntry
    var isWorking: Bool = false

    @State private var artworkURL: URL?

    var body: some View {
        HStack(spacing: QuietMetrics.Spacing.row) {
            QuietArtwork(
                url: artworkURL,
                title: playlist.title,
                kind: playlist.id.kind,
                edge: QuietMetrics.Artwork.queueRow,
                cornerRadius: QuietMetrics.Radius.forArtwork(edge: QuietMetrics.Artwork.queueRow)
            )
            .task(id: playlist.id) {
                artworkURL = await servers.artworkURL(for: playlist.artwork, size: 120)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .lineLimit(1)
                if let subtitle = playlist.subtitle {
                    Text(subtitle)
                        .font(QuietTypography.compactItemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isWorking {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
