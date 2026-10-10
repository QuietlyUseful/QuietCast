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
    @Environment(ServerStore.self) private var servers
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

    private var server: (any MediaServer)? {
        servers.server(providing: track.id.kind)
    }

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
            .navigationTitle("Add \(track.title) to")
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
        newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func load() async {
        guard let server else {
            error = .notAuthenticated
            isLoading = false
            return
        }
        do {
            let page = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 500))
            // A smart playlist's contents are its rules' output, so there is
            // nothing to add a track *to* — the server refuses, and offering it
            // is a row whose only outcome is "Couldn't add to …". Same for a
            // playlist somebody else owns.
            playlists = page.entries.filter { !$0.isReadOnly }
            error = nil
        } catch let serverError as ServerError {
            error = serverError
        } catch {
            self.error = .network(detail: error.localizedDescription)
        }
        isLoading = false
    }

    private func add(to playlist: MediaEntry) {
        guard let server, workingPlaylistID == nil else { return }
        workingPlaylistID = playlist.id
        Task {
            do {
                try await server.addToPlaylist(playlist.id, trackID: track.id)
                invalidateCache(for: playlist, on: server)
                QuietHaptics.toggle.play()
                router.showToast("Added to \(playlist.title)")
                dismiss()
            } catch {
                workingPlaylistID = nil
                router.showToast("Couldn't add to \(playlist.title)", isFailure: true)
            }
        }
    }

    private func createAndAdd() {
        let name = trimmedNewPlaylistName
        guard let server, !name.isEmpty else { return }
        newPlaylistName = ""
        Task {
            do {
                let playlist = try await server.createPlaylist(name: name)
                try await server.addToPlaylist(playlist.id, trackID: track.id)
                invalidateCache(for: playlist, on: server)
                QuietHaptics.toggle.play()
                router.showToast("Added to \(name)")
                dismiss()
            } catch {
                router.showToast("Couldn't create \(name)", isFailure: true)
            }
        }
    }

    /// Drops the stale pages a mutation just made wrong: the playlist list
    /// (its track count changed) and the playlist itself, if it happens to be
    /// cached. Nothing here needs to be awaited by the caller — dismissing
    /// does not depend on it finishing.
    private func invalidateCache(for playlist: MediaEntry, on server: any MediaServer) {
        let cache = LibraryCache()
        Task {
            await cache.remove(forKey: LibraryCache.key(serverID: server.id, target: .playlists))
            await cache.remove(
                forKey: LibraryCache.key(serverID: server.id, target: .playlist(id: playlist.id.remoteID))
            )
        }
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
