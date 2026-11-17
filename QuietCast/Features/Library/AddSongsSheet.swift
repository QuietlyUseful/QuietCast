import SwiftUI
import QuietCastCore

/// Add songs to a playlist from its own page: a search over the music
/// server, each result with an Add that turns into a tick, as many as the
/// listener likes before Done. What is searched, what a result is and what
/// adding does are Core's (`PlaylistSongSearch`), which Android's sheet
/// uses too.
struct AddSongsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    @State private var search: PlaylistSongSearch
    @State private var query = ""

    init(playlist: MediaEntry) {
        _search = State(initialValue: PlaylistSongSearch(playlist: playlist, services: AppServices.shared))
    }

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Its own header, not a navigation bar: in a sheet iOS 26 folds a
            // searchable bar's title and trailing item away behind the
            // field, which left this with no name and no Done.
            HStack {
                Text(verbatim: PlaylistSongSearch.title)
                    .font(QuietTypography.subtitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(PlaylistSongSearch.doneTitle) { dismiss() }
                    .fontWeight(.semibold)
                    .quietMinimumTarget()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 10)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(QuietColours.textSecondary)
                TextField(text: $query, prompt: Text(verbatim: PlaylistSongSearch.prompt)) { EmptyView() }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isFieldFocused)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(QuietColours.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear text")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(QuietColours.surface, in: Capsule())
            .padding(.horizontal, 20)
            .padding(.bottom, 8)

            ScrollView {
                if search.isSearching, search.results.isEmpty {
                    QuietSkeletonList(count: 4, showsArtwork: true)
                        .quietSkeleton("Searching")
                        .padding(.horizontal, 20)
                } else if let failure = search.failure {
                    ContentUnavailableView {
                        Label("Couldn't search", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: failure)
                    }
                    .padding(.top, 40)
                } else if search.results.isEmpty {
                    ContentUnavailableView {
                        Label(PlaylistSongSearch.title, systemImage: "text.badge.plus")
                    } description: {
                        Text(verbatim: query.trimmingCharacters(in: .whitespaces).isEmpty
                             ? PlaylistSongSearch.hint(for: search.playlist)
                             : PlaylistSongSearch.nothingFound(for: query))
                    }
                    .padding(.top, 40)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(search.results.enumerated()), id: \.offset) { _, entry in
                            row(for: entry)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(QuietColours.background.ignoresSafeArea())
        .onChange(of: query) { _, text in search.setQuery(text) }
        .onAppear { isFieldFocused = true }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func row(for entry: MediaEntry) -> some View {
        let added = search.addedIDs.contains(entry.id)
        let working = search.workingID == entry.id
        return HStack(spacing: 12) {
            MediaRow(
                entry: entry,
                resolveArtwork: { await AppServices.shared.servers.artworkURL(for: $0.artwork, size: 120) },
                progress: nil,
                isDownloaded: false,
                detail: entry.role == .album ? CoreStrings.text("Album") : entry.subtitle
            )
            Button {
                add(entry)
            } label: {
                ZStack {
                    if working {
                        ProgressView()
                    } else {
                        Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(added ? QuietColours.success : QuietColours.accent)
                    }
                }
                .quietHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(search.workingID != nil)
            .accessibilityLabel(Text(verbatim: added ? PlaylistSongSearch.addedLabel : PlaylistSongSearch.addLabel))
        }
        .padding(.vertical, 6)
    }

    private func add(_ entry: MediaEntry) {
        Task {
            let outcome = await search.add(entry)
            if outcome.added {
                QuietHaptics.toggle.play()
            } else {
                router.showToast(translated: outcome.message, isFailure: true)
            }
        }
    }
}
