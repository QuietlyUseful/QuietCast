import SwiftUI
import QuietCastCore

/// Find a podcast and subscribe to it (1.3 F10). Subscribing adds the show
/// to the listener's Audiobookshelf server; what is searched, what may be
/// added and what is said are Core's (`PodcastSubscribing`).
///
/// **Built from the pieces every other screen is built from**, after the
/// first version was not (the developer, 2026-11-15: "does NOT look good at
/// all, and doesn't match the aesthetics of the rest of the app"). That one
/// drew its own header, its own lettered squares for covers, its own filled
/// capsule for a button and its own sizes of type. This one is a sheet with
/// a navigation bar, as Settings is; a list of results on a card, as Search's
/// are; and a show's page laid out as a show's page in the Library is: the
/// cover over a wash of its own colour, who makes it in the accent, one
/// prominent glass button, then what there is to hear.
///
/// **Covers are the podcast's own**, fetched from the directory's image
/// servers (the developer's decision, same day). It is the one screen where
/// the phone asks anyone but the listener's servers for anything, and the
/// privacy page and Help say so. No credential goes with the request
/// (`PinnedURLSession.data(from:)` signs only a URL on a listener's server).
struct AddPodcastSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    @State private var store = PodcastSubscribing(services: AppServices.shared)
    @State private var query: String
    @State private var path: [PodcastPage] = []
    @FocusState private var isFieldFocused: Bool

    /// What to search for as the sheet opens: the words the listener had
    /// typed on the Search tab when they asked for new podcasts.
    private let initialTerm: String?

    init(term: String? = nil) {
        initialTerm = term
        _query = State(initialValue: term ?? "")
    }

    /// One type for everything this stack pushes (CLAUDE.md: two
    /// `navigationDestination` registrations on one stack double their pushes).
    enum PodcastPage: Hashable {
        case result(PodcastDirectoryResult)
        case feed(URL)
    }

    private var accent: QuietAccent { .podcast }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: QuietMetrics.Spacing.section) {
                    searchField
                    content
                }
                .padding(.horizontal, QuietMetrics.screenInset)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle(Text(verbatim: PodcastSubscribing.title))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Text(verbatim: PlaylistSongSearch.doneTitle)
                    }
                }
            }
            .navigationDestination(for: PodcastPage.self) { page in
                PodcastShowPage(store: store, page: page) { outcome in
                    finish(outcome)
                }
            }
        }
        .tint(accent.colour)
        .task {
            await store.load()
            if let initialTerm, !initialTerm.isEmpty {
                submit()
            } else if store.access?.canAdd == true {
                isFieldFocused = true
            }
        }
        .onChange(of: query) { _, text in
            // Emptying the field clears what was found; typing asks nothing.
            if text.trimmingCharacters(in: .whitespaces).isEmpty { store.clear() }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Searching

    /// The field `AddSongsSheet` has, on the page rather than in the bar: in
    /// a sheet, iOS 26 folds a searchable bar's title and trailing item away
    /// behind the field.
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityHidden(true)
            TextField(text: $query, prompt: Text(verbatim: PodcastSubscribing.prompt)) { EmptyView() }
                .font(QuietTypography.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.search)
                .focused($isFieldFocused)
                // Asked for, not typed: the server passes these words on to
                // the podcast directory.
                .onSubmit { submit() }
            if !query.isEmpty {
                Button {
                    query = ""
                    isFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(QuietColours.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: QuietGlass.minimumHitTarget)
        .background(QuietColours.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(QuietColours.separator, lineWidth: 1 / 3) }
    }

    /// Return, or the term the Search tab handed over. A feed's address
    /// opens that feed's page; anything else is searched for.
    private func submit() {
        if let feed = PodcastMatching.feedURL(in: query) {
            isFieldFocused = false
            path = [.feed(feed)]
        } else {
            store.search(query)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let access = store.access, !access.canAdd {
            QuietNotice(
                symbol: "person.badge.key",
                title: PodcastSubscribing.title,
                message: store.accessFailure ?? PodcastSubscribing.adminOnly
            )
        } else if let access = store.access, access.addableLibraries.isEmpty {
            QuietNotice(symbol: "folder.badge.questionmark", title: PodcastSubscribing.title, message: PodcastSubscribing.nowhereToAdd)
        } else if store.isSearching {
            QuietSkeletonList(count: 5, showsArtwork: true)
                .quietSkeleton("Searching")
        } else if let failure = store.failure {
            QuietNotice(symbol: "exclamationmark.triangle", title: String(localized: "Couldn't search"), message: failure)
        } else if store.results.isEmpty {
            if store.searchedTerm.isEmpty {
                QuietNotice(symbol: accent.symbolName, title: PodcastSubscribing.introTitle, message: PodcastSubscribing.hint)
            } else {
                QuietNotice(
                    symbol: "magnifyingglass",
                    title: PodcastSubscribing.nothingFound(for: store.searchedTerm),
                    message: PodcastSubscribing.nothingFoundAdvice
                )
            }
        } else {
            results
        }
    }

    /// The results on one card, as a grouped list's rows are.
    private var results: some View {
        VStack(spacing: 0) {
            ForEach(Array(store.results.enumerated()), id: \.offset) { index, result in
                NavigationLink(value: PodcastPage.result(result)) {
                    PodcastResultRow(result: result, isSubscribed: store.existing(result) != nil)
                }
                .buttonStyle(.quietPressRow)
                if index < store.results.count - 1 {
                    Rectangle()
                        .fill(QuietColours.separator)
                        .frame(height: 1 / 3)
                        .padding(.leading, PodcastResultRow.textInset)
                }
            }
        }
        .quietCard()
    }

    private func finish(_ outcome: PodcastSubscribing.Outcome) {
        router.showToast(translated: outcome.message, isFailure: !outcome.succeeded)
        guard outcome.succeeded else {
            QuietHaptics.failure.play()
            return
        }
        QuietHaptics.success.play()
        Task {
            // Every list and Home: the library has a show it did not have.
            await AppServices.shared.servers.refreshContent()
            dismiss()
            // Straight into it, as a new playlist opens itself.
            if let show = outcome.show { router.open(show) }
        }
    }
}

// MARK: - One result

private struct PodcastResultRow: View {
    let result: PodcastDirectoryResult
    let isSubscribed: Bool

    @Environment(\.dynamicTypeSize) private var typeSize

    private static let inset: CGFloat = 14
    /// Where a row's text starts at ordinary text sizes, for the hairline
    /// between rows.
    static let textInset: CGFloat = inset + QuietMetrics.Artwork.thumbnail + QuietMetrics.Spacing.row

    var body: some View {
        HStack(spacing: QuietMetrics.Spacing.row) {
            QuietArtwork(
                url: result.artworkURL,
                title: result.title,
                kind: .podcast,
                edge: QuietMetrics.Artwork.thumbnail(for: typeSize)
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: result.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let author = result.author, !author.isEmpty {
                    Text(verbatim: author)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
                if isSubscribed {
                    // A word as well as a colour and a tick.
                    Label {
                        Text(verbatim: PodcastSubscribing.subscribedLabel)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .font(QuietTypography.caption.weight(.semibold))
                    .foregroundStyle(QuietColours.success)
                    // One word, never broken across two lines: at the
                    // largest text sizes it read "Sub-" and "scribed".
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(QuietColours.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 10)
        .quietTappableRow()
    }
}

// MARK: - One show

/// A show before it is subscribed to, laid out as a show's page in the
/// Library is (`CollectionDetailView`'s header), so the page a listener
/// lands on after subscribing is the one they were just looking at, filled in.
private struct PodcastShowPage: View {
    let store: PodcastSubscribing
    let page: AddPodcastSheet.PodcastPage
    let onSubscribed: (PodcastSubscribing.Outcome) -> Void

    private var accent: QuietAccent { .podcast }
    private var show: PodcastSubscribing.Preview? { store.preview }

    var body: some View {
        ScrollView {
            VStack(spacing: QuietMetrics.Spacing.shelf) {
                header
                if let show {
                    if show.isLoading {
                        QuietSkeletonList(count: 4, showsArtwork: false)
                            .quietSkeleton("Loading")
                    } else if let failure = show.failure {
                        QuietNotice(symbol: "exclamationmark.triangle", title: PodcastSubscribing.feedFailureTitle, message: failure)
                    } else if let feed = show.feed {
                        if show.existing == nil { options }
                        about(feed)
                        episodes(feed)
                    }
                }
            }
            .padding(.horizontal, QuietMetrics.screenInset)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color.clear.quietArtworkBackground(url: show?.artworkURL, fallback: accent.colour))
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: page) {
            switch page {
            case let .result(result): await store.open(result)
            case let .feed(url): await store.open(feedAt: url)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 14) {
            QuietArtwork(
                url: show?.artworkURL,
                title: show?.title ?? "",
                kind: .podcast,
                edge: QuietMetrics.Artwork.header,
                cornerRadius: QuietMetrics.Radius.large
            )
            .shadow(color: .black.opacity(0.3), radius: 20, y: 10)

            VStack(spacing: 4) {
                Text(verbatim: show?.title ?? "")
                    .font(QuietTypography.subtitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                if let author = show?.author, !author.isEmpty {
                    Text(verbatim: author)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(accent.colour)
                        .multilineTextAlignment(.center)
                }
                if let facts = show?.facts, !facts.isEmpty {
                    Text(verbatim: facts)
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                }
            }

            action
        }
        .frame(maxWidth: .infinity)
    }

    /// Subscribe, where a show's page has Play; or that it is here already.
    @ViewBuilder
    private var action: some View {
        if show?.existing != nil {
            Label {
                Text(verbatim: PodcastSubscribing.subscribedLabel)
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            .labelStyle(.titleAndIcon)
            .font(QuietTypography.itemTitle)
            .foregroundStyle(QuietColours.success)
            .frame(maxWidth: .infinity, minHeight: 46)
            .quietGlassControl(interactive: false)
        } else {
            Button {
                Task { onSubscribed(await store.subscribe()) }
            } label: {
                ZStack {
                    // Kept in the layout while it works, so the button does
                    // not change width under the finger.
                    Label {
                        Text(verbatim: PodcastSubscribing.subscribeTitle)
                    } icon: {
                        Image(systemName: "plus")
                    }
                    .labelStyle(.titleAndIcon)
                    .font(QuietTypography.itemTitle)
                    .opacity(store.isSubscribing ? 0 : 1)
                    if store.isSubscribing { ProgressView() }
                }
                .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.glassProminent)
            .tint(accent.colour)
            .disabled(!store.canSubscribe)
        }
    }

    // MARK: What the server will do

    private var options: some View {
        @Bindable var store = store
        return VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                if store.choosesLibrary, let libraries = store.access?.addableLibraries {
                    Picker(selection: $store.libraryID) {
                        ForEach(libraries) { library in
                            Text(verbatim: library.name).tag(Optional(library.id))
                        }
                    } label: {
                        Text(verbatim: PodcastSubscribing.libraryTitle)
                            .foregroundStyle(QuietColours.textPrimary)
                    }
                    .pickerStyle(.menu)
                    .optionRow()
                    hairline
                }
                Toggle(isOn: $store.getsLatestEpisode) {
                    Text(verbatim: PodcastSubscribing.latestEpisodeTitle)
                }
                .optionRow()
                hairline
                Toggle(isOn: $store.fetchesNewEpisodes) {
                    Text(verbatim: PodcastSubscribing.newEpisodesTitle)
                }
                .optionRow()
            }
            .font(QuietTypography.body)
            .tint(accent.colour)
            .quietCard()

            // Under the card, as a settings group's footer is.
            Text(verbatim: PodcastSubscribing.newEpisodesFootnote)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .padding(.horizontal, 14)
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(QuietColours.separator)
            .frame(height: 1 / 3)
            .padding(.leading, 14)
    }

    // MARK: What there is to hear

    @ViewBuilder
    private func about(_ feed: PodcastFeed) -> some View {
        if let summary = feed.summary, !summary.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                heading(PodcastSubscribing.aboutHeading)
                Text(verbatim: summary)
                    .font(QuietTypography.body)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func episodes(_ feed: PodcastFeed) -> some View {
        let latest = Array(feed.episodes.prefix(5))
        if !latest.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                heading(PodcastSubscribing.latestEpisodesHeading)
                VStack(spacing: 0) {
                    ForEach(Array(latest.enumerated()), id: \.offset) { index, episode in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: episode.title)
                                .font(QuietTypography.itemTitle)
                                .foregroundStyle(QuietColours.textPrimary)
                                .lineLimit(2)
                            if let detail = Self.detail(for: episode) {
                                Text(verbatim: detail)
                                    .font(QuietTypography.itemSubtitle)
                                    .foregroundStyle(QuietColours.textSecondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .accessibilityElement(children: .combine)
                        if index < latest.count - 1 { hairline }
                    }
                }
                .quietCard()
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .font(QuietTypography.section)
            .foregroundStyle(QuietColours.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    /// "2 days ago · 1h 2m", drawn now and never kept (§3.57).
    private static func detail(for episode: PodcastFeed.Episode) -> String? {
        var parts: [String] = []
        if let published = episode.publishedAt { parts.append(published.relativeDescription) }
        if let duration = episode.duration, duration > 0 { parts.append(duration.formattedDuration) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private extension View {
    /// One row of the options card: a settings row's insets and height.
    func optionRow() -> some View {
        padding(.horizontal, 14)
            // Room above and below when the label wraps at a large text
            // size, where it otherwise met the card's edge.
            .padding(.vertical, 8)
            .frame(minHeight: 50)
    }
}

// MARK: - A state with nothing to list

/// The symbol on the kind's soft colour, a title and a sentence: what the
/// sheet shows before a search, when a search finds nothing, and when the
/// account may not add at all.
private struct QuietNotice: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title.weight(.medium))
                .foregroundStyle(QuietAccent.podcast.colour)
                .frame(width: 72, height: 72)
                .background(QuietAccent.podcast.softColour, in: Circle())
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(QuietTypography.headline)
                .foregroundStyle(QuietColours.textPrimary)
                .multilineTextAlignment(.center)
            Text(verbatim: message)
                .font(QuietTypography.itemSubtitle)
                .foregroundStyle(QuietColours.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 48)
    }
}
