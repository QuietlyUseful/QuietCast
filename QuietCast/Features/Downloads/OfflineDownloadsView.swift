import SwiftUI
import QuietCastCore

/// What tapping a multi-manifest group on the Downloads tab opens.
///
/// Resolved once, at the tap — in `groupRow` — rather than inside
/// `.navigationDestination`'s own closure. That distinction is the actual
/// fix behind a real, repeated bug: an album pushed via a value derived
/// *inside* the destination closure kept getting rebuilt from scratch while
/// anything at all was downloading, anywhere in the app, because
/// `DownloadManager.recordProgress` reassigns the whole `manifests` array on
/// every byte of progress — a closure reading `downloads.manifests` re-runs
/// dozens of times a second the moment any transfer is active. `.collection`
/// carries its `MediaEntry` by value; a `MediaEntry`'s title and artwork are
/// fixed at download time, so once built it needs nothing further from
/// `DownloadManager` and stays equal across every one of those reassignments.
private enum GroupDestination: Hashable {
    case collection(MediaEntry)
    case group(DownloadGroup.Key)
}

/// The Downloads tab.
///
/// Reports partial downloads honestly. A book with twelve of fifteen parts is
/// not "downloaded" — it plays up to a point and then stops, and saying so
/// before someone boards a plane is the entire value of this screen.
///
/// **Browsing groups; editing doesn't.** A show's episodes or an artist's
/// tracks are folded into one row while you're looking around — the shape
/// Apple Podcasts and Spotify both use — but the moment "Select" is tapped
/// the list drops back to the exact flat layout it always had, so bulk
/// remove/keep never has to reason about selecting *through* a group. Active
/// transfers and anything that needs attention are never grouped, in either
/// mode — those are precisely the rows that need to stay individually
/// visible, which is the reason this screen has separate sections for them
/// at all.
struct OfflineDownloadsView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(AppRouter.self) private var router
    @Environment(DownloadManager.self) private var downloads
    @Environment(PlaybackController.self) private var player
    @Environment(ProStore.self) private var pro
    @State private var confirmingRemoveAll = false
    /// What multi-select has picked. Empty and unused until editing starts.
    @State private var selection: Set<MediaID> = []
    @State private var isEditing = false
    @State private var confirmingRemoveSelected = false
    /// `nil` means every kind. There was no way to ask this screen "just the
    /// podcasts" at all — music, audiobooks and episodes queued for a long
    /// drive sat in one undifferentiated list, sorted only by state.
    @State private var kindFilter: MediaKind?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !downloads.manifests.isEmpty {
                    storageSummary
                }

                // Only for a listener who has not bought Pro, and only here:
                // the one screen that is about downloads says how many of
                // the free ones are left, so the paywall is never a surprise.
                if !pro.isPro {
                    freeAllowance
                }

                // Visible, not a toolbar menu — the same reasoning
                // `LibraryFilterBar` was built on. Shown whenever there is
                // something to filter *between*, or whenever a filter is
                // already narrowing the list — the second half matters on
                // its own: removing the last download of the kind currently
                // filtered to leaves `availableKinds` with only one entry,
                // and without this the only way back to "All" would have
                // disappeared along with it.
                if !downloads.manifests.isEmpty, availableKinds.count > 1 || kindFilter != nil {
                    kindFilterBar
                }

                Group {
                    if downloads.manifests.isEmpty {
                        ContentUnavailableView {
                            Label("Nothing downloaded", systemImage: "arrow.down.circle")
                        } description: {
                            Text("Download a book or album and it will play without a connection.")
                        } actions: {
                            // The screen explained the feature and then offered no
                            // way to use it. Downloads start in the Library.
                            Button("Find something to download") {
                                router.route(to: .library)
                            }
                            .buttonStyle(.glassProminent)
                        }
                    } else {
                        list
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle("Downloads")
            // Pushes `GroupDestination`, resolved *once*, at the moment of
            // the tap, in `groupRow` — not re-derived inside this closure
            // from `downloads.manifests` on every call. That was tried first
            // and still failed, for a reason two rounds of a real device log
            // took to actually find: `DownloadManager.recordProgress`
            // reassigns the *entire* `manifests` array on every single byte
            // of progress from *any* active download anywhere in the app —
            // not just this album's. A destination closure that reads
            // `downloads.manifests` is therefore re-invoked dozens of times a
            // second the moment anything at all is downloading, which is
            // exactly what the log showed: the repeated `getAlbum.view`
            // calls and the podcast episode mid-download both landed in the
            // same session. Even a `Hashable`-stable path *key* doesn't fix
            // that, because the *content* built from a live lookup inside
            // the closure keeps changing shape underneath it. `.collection`
            // carries its `MediaEntry` directly — title and artwork, both
            // fixed at download time, nothing a transfer ever touches — so
            // once resolved it needs nothing further from `downloads` at
            // all, and re-evaluating this closure produces the exact same
            // value every time regardless of what else is downloading.
            .navigationDestination(for: GroupDestination.self) { destination in
                switch destination {
                case let .collection(entry):
                    CollectionDetailView(parent: entry)
                case let .group(key):
                    // **The key goes through; the lookup does not.** This
                    // branch used to resolve the group here, from
                    // `downloads.manifests`, which is the very thing the note
                    // above says was tried and failed for `.collection` — the
                    // array is reassigned on every byte of progress from any
                    // transfer in the app, so this closure re-ran dozens of
                    // times a second and handed back a different value each
                    // time, rebuilding the pushed screen underneath whoever
                    // was reading it. Only `.collection` was moved off it at
                    // the time. `DownloadGroupDetailView` observes `downloads`
                    // itself and does its own lookup, so the value produced
                    // here is now identical on every evaluation.
                    DownloadGroupDetailView(key: key)
                }
            }
            .toolbar {
                if !downloads.manifests.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(isEditing ? "Done" : "Select") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isEditing.toggle()
                                if !isEditing { selection = [] }
                            }
                        }
                    }

                    // "Remove all" was the only bulk action, which made clearing
                    // out six finished books an all-or-nothing choice: keep the
                    // one you have not listened to, or remove it along with the
                    // rest and fetch it again.
                    ToolbarItem(placement: .topBarLeading) {
                        if isEditing {
                            Button("Remove all", role: .destructive) {
                                confirmingRemoveAll = true
                            }
                        }
                    }

                    ToolbarItemGroup(placement: .bottomBar) {
                        if isEditing {
                            Button("Remove", role: .destructive) {
                                confirmingRemoveSelected = true
                            }
                            .disabled(selection.isEmpty)

                            Spacer()

                            Text(selectionSummary)
                                .font(QuietTypography.caption)
                                .foregroundStyle(QuietColours.textSecondary)

                            Spacer()

                            Button(keepsAllSelected ? "Don't keep" : "Keep") {
                                setKeptOnSelection(!keepsAllSelected)
                            }
                            .disabled(selection.isEmpty)
                        }
                    }
                }
            }
            .confirmationDialog(
                "Remove all downloads?",
                isPresented: $confirmingRemoveAll,
                titleVisibility: .visible
            ) {
                Button("Remove all", role: .destructive) {
                    Task { await downloads.removeAll() }
                    isEditing = false
                    selection = []
                }
            } message: {
                Text("This frees \(Self.bytes(downloads.bytesOnDisk)). Everything stays on your server.")
            }
            .confirmationDialog(
                selection.count == 1 ? "Remove this download?" : "Remove \(selection.count) downloads?",
                isPresented: $confirmingRemoveSelected,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    removeSelection()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This frees \(Self.bytes(selectedBytes)). Everything stays on your server.")
            }
            .task { await downloads.refresh() }
            .refreshable { await downloads.refresh() }
            // A download finishing or being evicted while the list is in edit
            // mode would otherwise leave ids selected that no row can show.
            .onChange(of: downloads.manifests.map(\.id)) { _, ids in
                selection.formIntersection(Set(ids))
            }
        }
    }

    // MARK: - Storage summary

    /// Item count and total size at a glance, the way Spotify and Apple Music
    /// both lead their downloaded-content screens — this was previously only
    /// on Settings → Downloads, one tap and a context switch away from the
    /// screen where the number actually matters.
    private var storageSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .foregroundStyle(QuietColours.textSecondary)
                Text(storageSummaryText)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Spacer(minLength: 0)
            }
            if let limitBytes = downloads.storageLimit.bytes {
                ProgressView(value: min(1, Double(downloads.bytesOnDisk) / Double(limitBytes)))
                    .tint(nearingStorageLimit(limitBytes) ? QuietColours.warning : QuietColours.accent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
    }

    /// "Free downloads left: 2", and the way to more of them.
    ///
    /// A count after a colon rather than "2 free downloads left": the number
    /// then needs no plural form, and Arabic has six.
    private var freeAllowance: some View {
        Button {
            router.route(to: .pro(.downloads))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "seal")
                    .foregroundStyle(QuietColours.accent)
                    .accessibilityHidden(true)
                Text("Free downloads left: \(pro.freeDownloadsLeft)")
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                Spacer(minLength: 8)
                Text("QuietCast Pro")
                    .font(QuietTypography.itemSubtitle.weight(.semibold))
                    .foregroundStyle(QuietColours.accent)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(QuietColours.accent)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20)
            .frame(minHeight: QuietGlass.minimumHitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.quietPressRow)
        .accessibilityHint("Shows what QuietCast Pro adds.")
    }

    private var storageSummaryText: String {
        let count = downloads.manifests.count
        let size = Self.bytes(downloads.bytesOnDisk)
        // Two whole sentences from the catalogue, each with its plural forms,
        // not an English noun, an `s` and " of " joined by hand.
        if let limitBytes = downloads.storageLimit.bytes {
            return String(localized: "\(count) items · \(size) of \(Self.bytes(limitBytes))")
        }
        return String(localized: "\(count) items · \(size)")
    }

    private func nearingStorageLimit(_ limitBytes: Int64) -> Bool {
        guard limitBytes > 0 else { return false }
        return Double(downloads.bytesOnDisk) / Double(limitBytes) > 0.9
    }

    // MARK: - Multi-select

    private var selectedManifests: [DownloadManifest] {
        downloads.manifests.filter { selection.contains($0.id) }
    }

    private var selectedBytes: Int64 {
        selectedManifests.reduce(0) { $0 + $1.downloadedBytes }
    }

    private var selectionSummary: String {
        guard !selection.isEmpty else { return String(localized: "Nothing selected") }
        return String(localized: "\(selection.count) selected · \(Self.bytes(selectedBytes))")
    }

    /// Whether Keep would be a no-op, so the button offers the other one.
    private var keepsAllSelected: Bool {
        !selectedManifests.isEmpty && selectedManifests.allSatisfy(\.isKept)
    }

    private func removeSelection() {
        let ids = Array(selection)
        QuietHaptics.removal.play()
        remove(ids)
        selection = []
        isEditing = false
    }

    private func removeGroup(_ group: DownloadGroup) {
        remove(group.manifests.map(\.id))
    }

    /// Takes rows off the screen now, and deletes the files behind them.
    ///
    /// **The two halves are separate on purpose.** Both of these used to loop
    /// `await downloads.remove(id)` once per track, and every one of those
    /// publishes redrew the album's row with one fewer track — so swiping a
    /// 40-track playlist away made it count itself down, 40, 39, 38, before
    /// finally going. `forget` is the one publish that removes the rows, wrapped
    /// in `withAnimation` because a mutation on the far side of an `await`
    /// cannot be animated by the view that asked for it; `remove` is the disk
    /// and network work, which nobody has any reason to watch.
    private func remove(_ ids: [MediaID]) {
        guard !ids.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            downloads.forget(ids)
        }
        Task { await downloads.remove(ids) }
    }

    private func setKeptOnSelection(_ isKept: Bool) {
        let ids = Array(selection)
        QuietHaptics.toggle.play()
        // One store write and one publish, rather than one of each per track.
        Task { await downloads.setKept(isKept, for: ids) }
    }

    // MARK: - List

    // Two separate `List` initialisers, not one `List(selection:)` shown
    // unconditionally — the actual cause of the repeated double-navigation
    // bug two rounds of narrower fixes both missed, because both were aimed
    // at the destination side, and this was on the source side instead.
    // `browsingSections`' rows are grouped `NavigationLink`s with no
    // `MediaID` of their own to select — a group isn't a single download —
    // so they were never selection candidates, but the List was built with
    // a live `selection: $selection` binding across *both* modes regardless.
    // A `List(selection:)` with a row that offers no matching tag is a
    // documented rough edge: the console line from an earlier session,
    // `NavigationRequestObserver tried to update multiple times per frame`,
    // is that exact interaction — SwiftUI attempting to resolve the tap as a
    // selection *and* forward it to the `NavigationLink`, sometimes issuing
    // the navigation request twice. Editing mode is the only mode that ever
    // needs selection at all — `browsingSections` never has a selectable row
    // in it, by design (`editingSections`' own doc comment above) — so the
    // binding is only wired to the `List` that can actually use it.
    @ViewBuilder
    private var list: some View {
        if isEditing {
            List(selection: $selection) { editingSections }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .environment(\.editMode, .constant(.active))
                .animation(.easeInOut(duration: 0.25), value: downloads.manifests.map(\.id))
        } else {
            List { browsingSections }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .animation(.easeInOut(duration: 0.25), value: downloads.manifests.map(\.id))
        }
    }

    /// The flat layout this screen has always had — every manifest its own
    /// row, so multi-select never has to reason about selecting through a
    /// group.
    @ViewBuilder
    private var editingSections: some View {
        if !active.isEmpty {
            Section("Downloading") {
                ForEach(active) { row($0) }
            }
        }
        if !failed.isEmpty {
            Section("Needs attention") {
                ForEach(failed) { row($0) }
            }
        }
        if !offline.isEmpty {
            Section("On this device") {
                ForEach(offline) { row($0) }
            }
        }
        if let footerText {
            Section {} footer: { Text(footerText) }
        }
    }

    /// Grouped in every section, including while downloading.
    ///
    /// Downloading and Needs attention used to be flat, one row per file, so
    /// a 74-track playlist appeared as 74 tracks until the last one finished
    /// and only then became the one "Musicals" row the listener had asked for.
    /// `DownloadSections` groups first and then decides the section, so a
    /// playlist, album, show or book is one row whatever state its members are
    /// in. A group of one still draws as a plain row, with its own progress,
    /// Cancel and Retry.
    @ViewBuilder
    private var browsingSections: some View {
        let sections = DownloadSections(manifests: filteredManifests)
        if !sections.downloading.isEmpty {
            Section("Downloading") {
                ForEach(sections.downloading) { groupRow($0) }
            }
        }
        if !sections.needsAttention.isEmpty {
            Section("Needs attention") {
                ForEach(sections.needsAttention) { groupRow($0) }
            }
        }
        ForEach(sections.complete, id: \.kind) { section in
            Section {
                ForEach(section.groups) { group in
                    groupRow(group)
                }
            } header: {
                Text(Self.title(for: section.kind))
            }
        }
        if let footerText {
            Section {} footer: { Text(footerText) }
        }
    }

    private func row(_ manifest: DownloadManifest) -> some View {
        DownloadRowView(
            manifest: manifest,
            isEditing: isEditing,
            onPlay: { play(manifest) },
            // Through the same path a group's swipe takes, so a single row
            // leaves the list the same way an album does.
            onRemove: { remove([manifest.id]) },
            onToggleKeep: { Task { await downloads.setKept(!manifest.isKept, for: manifest.id) } },
            onCancel: { Task { await downloads.cancel(manifest.id) } },
            onRetry: { Task { await downloads.retry(manifest.id) } }
        )
    }

    /// A group of one is indistinguishable from a plain row and renders as
    /// one — forcing a tap into a "show" that holds a single episode would be
    /// friction with nothing behind it. A group of more than one resolves
    /// its destination *here*, once, rather than inside the
    /// `.navigationDestination` closure — see `GroupDestination`'s own doc
    /// comment for why that distinction is the actual fix.
    @ViewBuilder
    private func groupRow(_ group: DownloadGroup) -> some View {
        if group.manifests.count == 1, let only = group.manifests.first {
            row(only)
        } else {
            let destination = group.asCollectionEntry.map(GroupDestination.collection) ?? .group(group.id)
            NavigationLink(value: destination) {
                groupHeader(group)
            }
            .listRowBackground(QuietColours.surface)
            // The one thing this row could not do before: every other row on
            // this screen — a single download, a track once you're inside an
            // album — has always had a trailing swipe to remove it. A group
            // never did, so removing a whole downloaded album meant tapping
            // in and either multi-selecting every track or removing them one
            // swipe at a time.
            //
            // **Goes straight through, like every other swipe here.** It used
            // to raise a confirmation on the grounds that an album is a heavier
            // thing to lose than one track. That reasoning does not survive the
            // screen it is on: a swipe is already a deliberate two-stage
            // gesture, nothing on the server is touched, and re-downloading is
            // the same tap that put it here. A prompt that always gets the same
            // answer teaches people to dismiss prompts.
            .swipeActions(edge: .trailing) {
                Button("Remove", role: .destructive) {
                    QuietHaptics.removal.play()
                    removeGroup(group)
                }
                // What a single row offers in the same states, for the whole
                // group at once.
                if group.isTransferring {
                    Button("Cancel") {
                        QuietHaptics.toggle.play()
                        Task { for id in group.manifests.map(\.id) { await downloads.cancel(id) } }
                    }
                    .tint(QuietColours.warning)
                } else if group.needsAttention {
                    Button("Retry") {
                        QuietHaptics.toggle.play()
                        Task { for id in group.manifests.map(\.id) { await downloads.retry(id) } }
                    }
                    .tint(QuietColours.accent)
                }
            }
        }
    }

    private func groupHeader(_ group: DownloadGroup) -> some View {
        HStack(spacing: 12) {
            QuietArtwork(
                url: group.artworkURL,
                title: group.title,
                kind: group.kind,
                edge: QuietMetrics.Artwork.thumbnail(for: typeSize),
                cornerRadius: QuietMetrics.Radius.small
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(group.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .lineLimit(1)
                Text(groupSubtitle(group))
                    .font(QuietTypography.compactItemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
                if group.isTransferring {
                    ProgressView(value: group.fractionCompleted)
                        .tint(QuietAccent(group.kind).colour)
                }
            }

            Spacer(minLength: 8)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(group.title). \(groupSubtitle(group))")
    }

    /// Whole sentences, one per shape, so a translation can inflect them.
    /// These were built from an English noun and a hand-made "s", which no
    /// catalogue can translate and which was English in every language.
    private func groupSubtitle(_ group: DownloadGroup) -> String {
        let count = group.manifests.count
        if group.isTransferring || group.needsAttention {
            // How far through the collection, which is the question while it
            // is still arriving, rather than a size that is still growing.
            let done = group.completedCount
            return group.kind == .music
                ? String(localized: "\(done) of \(count) tracks downloaded")
                : String(localized: "\(done) of \(count) episodes downloaded")
        }
        let size = Self.bytes(group.downloadedBytes)
        return group.kind == .music
            ? String(localized: "\(count) tracks · \(size)")
            : String(localized: "\(count) episodes · \(size)")
    }

    /// Only while a kind filter narrows the list. Unfiltered it repeated the
    /// summary at the top word for word, "78 items · 2.94 GB" twice on one
    /// screen (forensic audit V6); filtered it says something the summary
    /// does not, which is how much of that is this kind.
    private var footerText: String? {
        guard let kind = kindFilter else { return nil }
        let count = filteredManifests.count
        let size = Self.bytes(filteredManifests.reduce(Int64(0)) { $0 + $1.downloadedBytes })
        return String(localized: "\(count) items in \(kind.collectionTitle) · \(size) · kept on this device only")
    }

    /// Filters the whole screen to one kind, or back to everything.
    /// A segmented control, the same shape `LibraryFilterBar` uses for the
    /// Library's own tab row — so this screen reads as working the same way
    /// rather than as a differently-shaped feature that happens to filter.
    private var kindFilterBar: some View {
        Picker("Filter", selection: $kindFilter) {
            Text("All").tag(MediaKind?.none)
            ForEach(availableKinds, id: \.self) { kind in
                Text(Self.title(for: kind)).tag(Optional(kind))
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .quietHaptic(.selection, on: kindFilter)
    }

    /// Every kind actually represented on this device, in the same reading
    /// order the Library uses — so the filter menu never lists a kind with
    /// nothing behind it, and doesn't reorder itself as downloads finish.
    private var availableKinds: [MediaKind] {
        let present = Set(downloads.manifests.map(\.id.kind))
        return MediaKind.allCases.filter(present.contains)
    }

    /// What every section below draws from. Unfiltered is every download;
    /// otherwise only the kind selected in the toolbar.
    private var filteredManifests: [DownloadManifest] {
        guard let kindFilter else { return downloads.manifests }
        return downloads.manifests.filter { $0.id.kind == kindFilter }
    }

    private var active: [DownloadManifest] {
        filteredManifests.filter {
            switch $0.state {
            case .queued, .downloading: true
            default: false
            }
        }
    }

    private var failed: [DownloadManifest] {
        filteredManifests.filter {
            switch $0.state {
            case .failed, .partial: true
            default: false
            }
        }
    }

    private var offline: [DownloadManifest] {
        filteredManifests.filter {
            if case .completed = $0.state { return true }
            return false
        }
    }

    private static func title(for kind: MediaKind) -> String {
        kind.collectionTitle
    }

    /// Plays straight from disk, so this works with no connection at all.
    private func play(_ manifest: DownloadManifest) {
        Task {
            guard let item = await downloads.offlineItem(for: manifest.id) else { return }
            player.resolveItem = { [downloads] entry in
                guard let offline = await downloads.offlineItem(for: entry.id) else {
                    throw ServerError.notFound(entry.id)
                }
                return offline
            }
            await player.play(item, as: manifest.asMediaEntry)
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

}
