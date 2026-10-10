import Foundation
import QuietCastCore
import os

#if canImport(CarPlay)
import CarPlay

/// Drives the CarPlay scene.
///
/// Built on the same stores as the phone through `AppServices`, so a book
/// resumed in the car is at the right position on the phone afterwards without
/// anything being synchronised between two copies of the app.
///
/// Three things shape everything here:
///
/// 1. **A driver is not reading.** Lists are short, text is cut to a glance, and
///    nothing needs more than one choice to start audio.
/// 2. **The connection is not to be trusted.** Downloads work with no server at
///    all, and every browse tab says what it is doing rather than sitting blank.
/// 3. **Nothing may block.** Templates appear immediately and fill in as the
///    servers answer.
/// `NSObject` because `CPNowPlayingTemplateObserver` is an Objective-C protocol
/// — that observer is the only way to hear the Up Next button being pressed.
@MainActor
final class CarPlayCoordinator: NSObject {
    private let interfaceController: CPInterfaceController
    private let services: AppServices

    private var templatesByTab: [CarPlayTab: CPListTemplate] = [:]
    private var rowsByTab: [CarPlayTab: [CarPlayRow]] = [:]
    /// The same store Home uses, so "Resume" in the car and "Continue listening"
    /// on the phone are the same list built by the same rules — including the
    /// server lookup that turns a saved position into something with a title.
    private let home = HomeStore()
    /// Which tabs the root was built with, so it is only rebuilt when the set
    /// actually changes.
    private var rootTabs: [CarPlayTab] = []
    /// Entries behind the rows, so choosing one can be played without asking the
    /// server what it was again.
    private var entriesByID: [MediaID: MediaEntry] = [:]
    private var loadingTabs: Set<CarPlayTab> = []
    /// The downloaded collection behind a row, keyed by every id that should
    /// lead to it.
    ///
    /// Two questions, one answer. A **collection** row on the Downloaded screen
    /// is not playable, so choosing it looks the group up here and lists it. A
    /// **track** row inside that list is playable, so choosing it looks up the
    /// same array and starts the whole collection from that track — which is
    /// what tapping a track in an album does on the phone, and the difference
    /// between a driver getting a playlist and getting one song followed by
    /// silence. The collection row's own id is its first member's, so both
    /// lookups land on the same entry; `isPlayable` is what tells them apart.
    private var offlineCollections: [MediaID: [MediaEntry]] = [:]

    /// Removes this coordinator's registration with `AppServices.observePlayback`.
    ///
    /// Held because the observer list outlives any one CarPlay connection —
    /// `AppServices` is a singleton and a car is connected to and disconnected
    /// from several times a day, so leaving registrations behind would
    /// accumulate one dead closure per drive.
    private var playbackObserver: UUID?

    /// The row selection being handled right now, so a second tap on the same
    /// row is ignored rather than racing the first — see `didSelect(_:in:)`.
    private var selection: Task<Void, Never>?

    /// Removes this coordinator's registration with
    /// `AppServices.observeDownloads`, for the same reason `playbackObserver`
    /// is held.
    private var downloadObserver: UUID?

    /// The Downloaded screen currently pushed, and the tab it belongs to, so a
    /// download finishing mid-drive can be added to it.
    ///
    /// **Weak.** The template's lifetime belongs to
    /// `CPInterfaceController`'s navigation stack — a driver popping back is
    /// what ends it, and holding it strongly would keep every Downloaded screen
    /// of the drive alive along with its row images.
    private weak var downloadedTemplate: CPListTemplate?
    private var downloadedTab: CarPlayTab?

    /// Covers already resolved, keyed by the row they belong to.
    ///
    /// **Every `CarPlayTemplates.update` builds fresh `CPListItem`s and spawns
    /// one artwork `Task` per row.** That was acceptable when a screen was
    /// built once; it is not once the Downloaded screen refreshes itself, which
    /// would respawn twenty-four tasks every time a part completed. A resolved
    /// image is set on the new item synchronously instead, and no task starts.
    ///
    /// Bounded, because these are decoded at `imageSize * 3` and a long drive
    /// through a large library would otherwise accumulate them for the whole
    /// connection.
    private var resolvedArtwork: [MediaID: UIImage] = [:]

    /// Set by `stop()`. After it, nothing may reach the interface controller.
    ///
    /// **A car can be unplugged while `start()` is still waiting on a server**,
    /// and so can a row tap, a category opening or the resume decision, each an
    /// unstructured task of its own. Every one of them used to carry on and
    /// re-root or push onto an interface controller whose scene had gone, and
    /// the tasks kept this coordinator alive after the scene had released it.
    /// Cancelling `start()` stops its network work; this flag is what stops
    /// all of them touching the screen, checked at the two places that do.
    private var isStopped = false
    /// Whether Now Playing's cover has been handed over again since this car
    /// connected. See `nowPlayingWillAppear()`.
    private var hasRepublishedOnAppear = false
    private static let maximumRememberedCovers = 96

    private static let log = Logger(
        subsystem: "uk.co.quietlyuseful.quietcast",
        category: "carplay"
    )

    init(interfaceController: CPInterfaceController, services: AppServices = .shared) {
        self.interfaceController = interfaceController
        CarPlayTemplates.carTraits = interfaceController.carTraitCollection
        self.services = services
        super.init()
        CPNowPlayingTemplate.shared.add(self)
        // Which screens the car shows: Now Playing is brought up to date as it
        // appears, however it was reached (see `nowPlayingWillAppear`). The
        // rest of what the delegate does is the C9 trace.
        interfaceController.delegate = self

        // **The car's Now Playing screen has to be told when the *phone*
        // changes what is playing.** `CarPlayTemplates.configure` decides the
        // transport buttons and whether Up Next is enabled, and its only
        // callers were `showNowPlaying()` — reached from four places, every one
        // of them the car starting the audio — and the three button handlers
        // themselves. So a track started on the phone in the cradle, or a
        // gapless roll into the next queue entry, left the car describing the
        // item before it: shuffle and repeat on an audiobook, no speed control,
        // and an Up Next button still lit over a queue that had emptied.
        playbackObserver = services.observePlayback { [weak self] id in
            NowPlayingTrace.note("CarPlay playback observer fired: \(id?.description ?? "nil")")
            self?.refreshNowPlaying()
        }

        // **The Downloaded screen was a snapshot.** `openDownloaded` read the
        // manifests once and built a template, so a podcast that finished
        // downloading during the drive did not appear on a screen the driver
        // was looking at — the exact property that got the standalone
        // Downloads tab deleted, inherited by the pushed screen.
        downloadObserver = services.observeDownloads { [weak self] _ in
            self?.refreshDownloadedIfShowing()
        }
    }

    /// Drops this coordinator as `CPNowPlayingTemplate`'s observer.
    ///
    /// `CPNowPlayingTemplate.shared` is a **process-wide singleton** that
    /// outlives every CarPlay session, and `add` has no automatic counterpart.
    /// The scene delegate does release this object on disconnect — but whether
    /// releasing it is enough depends on how the template holds its observers,
    /// which Apple does not document either way. If it holds them strongly,
    /// nothing here ever deallocates: one coordinator leaks per connection,
    /// and with it `entriesByID`, `offlineCollections`, and every row image it
    /// resolved at `imageSize * 3`. A car is connected to and disconnected
    /// from several times a day.
    ///
    /// So this is called **explicitly** from
    /// `CarPlaySceneDelegate.templateApplicationScene(_:didDisconnectInterfaceController:)`
    /// rather than left to `deinit`, which is the one arrangement that is
    /// correct whichever way the observer is held. Same shape as
    /// `WCSession.default`'s delegate in `PhoneWatchConnectivityCoordinator`,
    /// where the singleton is documented to hold its delegate strongly and the
    /// cleanup had nowhere else to go.
    ///
    /// Idempotent: `remove` for something that is not an observer is a no-op,
    /// so the `deinit` below cannot double-remove.
    func stop() {
        isStopped = true
        selection?.cancel()
        CPNowPlayingTemplate.shared.remove(self)
        // Same reasoning as the observer above: `AppServices` outlives every
        // CarPlay session, so a registration left behind is a dead closure it
        // calls for the rest of the process.
        if let playbackObserver {
            services.removePlaybackObserver(playbackObserver)
            self.playbackObserver = nil
        }
        if let downloadObserver {
            services.removeDownloadObserver(downloadObserver)
            self.downloadObserver = nil
        }
        resolvedArtwork.removeAll()
    }

    /// The other release path, for anything that drops this coordinator without
    /// going through the scene delegate. `isolated deinit` because
    /// `CPNowPlayingTemplate.shared` is main-actor state and a nonisolated
    /// deinit cannot touch it under Swift 6.
    isolated deinit {
        CPNowPlayingTemplate.shared.remove(self)
        if let playbackObserver {
            services.removePlaybackObserver(playbackObserver)
        }
        if let downloadObserver {
            services.removeDownloadObserver(downloadObserver)
        }
    }

    // MARK: - Lifecycle

    /// Gets the car on screen, then fills it in.
    ///
    /// **The order here is the whole thing.** This method used to run four
    /// sequential phases — `bootstrap()` (which ends in authenticating every
    /// server), `serversDidChange()` (a downloads refresh, a progress pull and a
    /// download resume), and a `loadResume()` that pulls progress again and
    /// browses — and only then called `setRoot()`. `setRoot` is the first pixel
    /// the driver sees. Three of those four phases are network, one behind the
    /// other, so on a real drive the car sat on a loading screen for **thirty to
    /// sixty seconds**, and longer with no signal, because a server that is
    /// unreachable does not refuse quickly, it times out.
    ///
    /// The class comment above has always said *"Nothing may block. Templates
    /// appear immediately and fill in as the servers answer."* That was the
    /// intent and the machinery for it already existed — `loadingTabs`,
    /// `CarPlayTemplates.update`, a root that rebuilds when the tab set changes.
    /// `start()` simply did not use it.
    ///
    /// So now: draw from what is already on disk, start the audio, and let the
    /// servers catch up.
    func start() async {
        services.prepareForPlayback()

        // 1. On screen, from local state only. Saved server descriptors,
        //    recorded positions and the download manifests are all read from
        //    disk, so this costs no round trips and works in an underground car
        //    park. **`prepare()`, not `bootstrap()`** — the latter ends in
        //    `connectAll()`, and with no signal that does not refuse, it times
        //    out. Everything below was behind that wait, which is why a phone
        //    full of downloads reported "No downloads on this device" for the
        //    first minutes of a drive.
        //
        //    **The root goes up before `prepare()`, not after it.** The car's
        //    scene is not answered until a root template is set, and FrontBoard
        //    kills an app whose scene stays unanswered: the developer's crash
        //    report of 2026-09-27 is `0x8BADF00D`, "scene-update watchdog
        //    transgression", with the main thread idle, fourteen minutes into
        //    a process launched in the background, after a blank car screen.
        //    `prepare()` is local, and was still waiting on something; the car
        //    must never wait with it. The tabs come from the saved servers and
        //    saved queues, read when those stores were made.
        setRoot()
        watchPro()
        watchModes()
        // **What is already playing, said to a car that has only just
        // arrived** (developer's CarPlay simulator, 2026-10-04). Music started
        // on the phone, then the car connected: Now Playing had no shuffle or
        // repeat buttons and no cover. Both were only ever handed to the car
        // by something that happened after it connected, an item change or
        // this coordinator pushing Now Playing itself, and the resume below
        // declines when something is already playing. So nothing did: the
        // trace shows no `template.configure` at all for that connection, and
        // a cover published 21 seconds before the car existed.
        refreshNowPlaying()
        services.player.republishNowPlaying()
        await services.prepare()
        guard !Task.isCancelled else { return }
        // Local positions arrive with `prepare()` and can add a Resume tab.
        if availableTabs != rootTabs { setRoot() }
        loadOffline(.resume)

        // 2. Audio, which is what the driver is actually here for. **Before
        //    `bootstrap()`, not after.** A downloaded book needs no server at
        //    all, and `resume(for:)` waits for one only when what it is resuming
        //    is not already on the device.
        //
        //    What it does — carry on, cue silently, or stand aside for another
        //    app that is already playing — is `ResumeRule`'s decision, not
        //    this file's. Now Playing is pushed only when something actually
        //    started: putting it up over a cue would take the driver off the
        //    list they are looking at to show them a paused screen.
        Task { [weak self] in
            guard let self else { return }
            let decision = await services.resume(for: .carPlay)
            // The audio carries on after a disconnect, as it should; only the
            // screen does not. `showNowPlaying` checks `isStopped` itself.
            guard case .play = decision else { return }
            showNowPlaying()
        }

        // 3. Everything the servers have to say. The tab bar is already up; this
        //    only ever adds to it.
        //
        //    The phone's window drives `serversDidChange` from a `.task(id:)` on
        //    connected kinds. With no window — a phone that went straight into a
        //    cradle — nothing else will.
        await services.bootstrap()
        guard !Task.isCancelled else { return }
        await services.serversDidChange()
        guard !Task.isCancelled else { return }
        home.attach(servers: services.servers.serversByKind)
        await loadAll()
    }

    /// The one way a template reaches the car. See `isStopped`.
    private func push(_ template: CPTemplate, what: String) {
        NowPlayingTrace.note("CarPlay push \(what) (\(String(describing: type(of: template))))")
        guard !isStopped else {
            Self.log.info("Not pushing \(what, privacy: .public): the car has disconnected")
            return
        }
        interfaceController.pushTemplate(template, animated: true) { _, error in
            if let error {
                Self.log.error("\(what, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)")
            }
        }
    }

    private func setRoot() {
        NowPlayingTrace.note("CarPlay setRoot")
        guard !isStopped else { return }
        let tabs = availableTabs
        rootTabs = tabs
        let templates = tabs.map { tab -> CPListTemplate in
            // A browse tab opens on its categories — Albums, Artists, Playlists
            // — rather than on a single flat list it could never lead out of.
            // Resume and Downloads have no categories and open on their items.
            let template = tab.libraryTab == nil
                ? CarPlayTemplates.list(
                    for: tab,
                    rows: rowsByTab[tab] ?? [],
                    isLoading: loadingTabs.contains(tab),
                    footnote: footnote(for: tab),
                    delegate: self
                )
                : CarPlayTemplates.categoryList(for: tab, delegate: self)
            templatesByTab[tab] = template
            return template
        }

        guard !templates.isEmpty else {
            // Nothing connected and nothing downloaded. A single honest screen
            // beats an empty tab bar.
            // The app's name is the one title that never translates.
            let empty = CPListTemplate(title: "QuietCast", sections: [])
            let message = CPListItem(
                text: CarPlayContent.emptyRootMessage(
                    hasServer: !services.servers.configuredKinds.isEmpty,
                    browsingUnlocked: browsingUnlocked
                ),
                detailText: nil
            )
            message.isEnabled = false
            empty.updateSections([CPListSection(items: [message])])
            interfaceController.setRootTemplate(empty, animated: true) { _, error in
                if let error { Self.log.error("Root failed: \(LogSafe.describe(error), privacy: .public)") }
            }
            return
        }

        Self.log.info(
            "Tabs: \(tabs.map(\.rawValue).joined(separator: ","), privacy: .public) (car allows \(CPTabBarTemplate.maximumTabCount, privacy: .public))"
        )
        let root = CPTabBarTemplate(templates: templates)
        interfaceController.setRootTemplate(root, animated: true) { _, error in
            if let error {
                Self.log.error("Root failed: \(LogSafe.describe(error), privacy: .public)")
            }
        }
    }

    /// Which tabs the car offers.
    ///
    /// Built from **configured** servers, not connected ones. `connectedKinds`
    /// cannot answer until the network has, so using it meant the tab bar was
    /// drawn empty and then changed shape once the servers replied — under a
    /// driver, mid-glance. A configured server that turns out to be unreachable
    /// shows its tab with its own empty message, which is the honest outcome and
    /// the one the browse tabs were already written to handle.
    private var availableTabs: [CarPlayTab] {
        CarPlayContent.availableTabs(
            connectedKinds: services.servers.configuredKinds,
            // **From local state, not from the resolved rows.** The line above
            // takes `configuredKinds` so the bar cannot reshape under a driver
            // once the servers reply; this one used `!resumableEntries.isEmpty`,
            // which at `setRoot()` time can only see *downloaded* items — so a
            // streamed book eight hours in produced no Resume tab, and
            // `loadAll()` then re-rooted the whole tab bar seconds into the
            // drive. Both inputs are answered without the network now.
            hasResumable: CarPlayContent.hasSomethingToResume(
                snapshots: services.lastPlayed.resumables,
                progress: services.progress.knownProgress
            ),
            // From what the App Store said last launch until it answers
            // again, so this too needs no network. See `watchPro()`.
            browsingUnlocked: browsingUnlocked,
            // The head unit's own ceiling. Exceeding it drops tabs silently, and
            // which ones go is not a decision to leave to the car.
            limit: CPTabBarTemplate.maximumTabCount
        )
    }

    /// Whether the browse tabs are on offer: `ProFeature.carPlayLibrary`.
    private var browsingUnlocked: Bool {
        services.pro.isUnlocked(.carPlayLibrary)
    }

    /// Redraws the root when QuietCast Pro is bought, restored or refunded.
    ///
    /// The first answer of a launch comes from what was known last time, and
    /// the App Store's own arrives a moment later, usually agreeing. When it
    /// does not, or when Pro is bought on the phone with the car connected,
    /// the tab bar has to follow. Observation fires once per registration,
    /// so this re-arms itself.
    /// Shuffle and repeat changed anywhere, on the phone, by Siri, from a
    /// steering wheel, reach the car's buttons: they are image buttons now
    /// and carry their lit state themselves (C9), so the car is told. The
    /// buttons are replaced only when that state really differs.
    private func watchModes() {
        withObservationTracking {
            _ = services.player.isShuffled
            _ = services.player.repeatMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped else { return }
                self.refreshNowPlaying()
                self.watchModes()
            }
        }
    }

    private func watchPro() {
        withObservationTracking {
            _ = services.pro.isPro
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped else { return }
                self.setRoot()
                self.watchPro()
            }
        }
    }

    // MARK: - Loading

    /// Everything the root needs. Browse tabs load nothing up front now — their
    /// root is a list of categories, and a category fetches when it is opened,
    /// which is also what stops a car connecting from firing three library
    /// requests nobody asked for.
    private func loadAll() async {
        // Downloads is no longer a tab: every browse tab opens on a "Downloaded"
        // category that reads the manifests at the moment it is pushed, which is
        // both scoped to the kind in front of the driver and never stale. The
        // tab was neither — it was built once on connection, so a podcast
        // downloaded during the drive left it still saying there was nothing on
        // the device.
        //
        // Resume may have grown once servers answered; rebuild the root if that
        // changed which tabs exist.
        await loadResume()
        guard !Task.isCancelled else { return }
        if rootTabs != availableTabs { setRoot() }
    }

    /// Resume, built by the same store and the same rules as the phone's Home.
    private func loadResume() async {
        await services.progress.refreshAll()
        guard !Task.isCancelled else { return }
        await home.refreshContinueListening(progress: services.progress.knownProgress)
        guard !Task.isCancelled else { return }
        let entries = home.continueListening
        for entry in entries { entriesByID[entry.id] = entry }
        apply(rows(for: entries), to: .resume)
    }

    private func loadOffline(_ tab: CarPlayTab) {
        guard case .resume = tab else { return }
        let entries = resumableEntries
        for entry in entries { entriesByID[entry.id] = entry }
        apply(rows(for: entries), to: tab)
    }

    private func load(_ tab: CarPlayTab) async {
        guard let kind = tab.requiredKind else { return loadOffline(tab) }
        guard let server = services.servers.server(providing: kind) else { return }

        loadingTabs.insert(tab)
        refresh(tab)
        defer {
            loadingTabs.remove(tab)
            refresh(tab)
        }

        // What each tab opens on. Books and music are browsed; podcasts open on
        // the newest episodes across every show, because a show is not something
        // you can play.
        let target: BrowseRequest.Target = switch tab {
        case .books: .recentlyAdded(kind: .audiobook)
        case .podcasts: .latestEpisodes
        case .music: .recentlyAdded(kind: .music)
        case .resume, .downloads: .recentlyAdded(kind: kind)
        }

        do {
            let page = try await server.browse(
                BrowseRequest(target: target, offset: 0, limit: CarPlayContent.maximumRows)
            )
            for entry in page.entries { entriesByID[entry.id] = entry }
            apply(rows(for: page.entries), to: tab)
            Self.log.info(
                "Loaded \(page.entries.count, privacy: .public) rows for \(tab.rawValue, privacy: .public)"
            )
        } catch {
            // A failure leaves the tab's empty message rather than an error a
            // driver would have to read and act on.
            Self.log.error(
                "\(tab.rawValue, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// What the Resume tab has to offer.
    ///
    /// Was built by mapping saved positions through `entriesByID` — a cache
    /// populated only by browsing — or through downloads. On a cold CarPlay
    /// launch both are empty, so this returned nothing, the tab was filtered out
    /// of the root, and the root was never rebuilt. The one screen a drive
    /// starts with could not appear at all.
    private var resumableEntries: [MediaEntry] {
        let resolved = home.continueListening
        guard resolved.isEmpty else { return resolved }
        // Falls back to what can be described from a manifest alone, which is
        // what keeps Resume working with no signal.
        return services.progress.knownProgress.values
            // `HomeStore.startedThreshold`, not a hardcoded 30. The car had its
            // own copy and Home had lowered its to 5 to agree with
            // Audiobookshelf's own Continue Listening — so an episode dipped
            // into for twenty seconds showed on the phone and not in the car.
            .filter {
                $0.id.kind.resumesPosition
                    && !$0.isFinished
                    && $0.position > HomeStore.startedThreshold
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(CarPlayContent.maximumRows)
            .compactMap { downloadedEntry(for: $0.id) }
    }

    /// A resumable item that is downloaded can be described from its manifest
    /// alone, which is what makes Resume work with no signal.
    private func downloadedEntry(for id: MediaID) -> MediaEntry? {
        guard let manifest = services.downloads.manifest(for: id) else { return nil }
        // Built through `offlineRole` and `artworkURL` rather than by hand: the
        // hand-written version guessed the role from the kind, and dropped the
        // cover the manifest was carrying — so a resumable book had a blank
        // square beside it on the one screen that has no server to ask.
        return MediaEntry(
            id: id,
            role: id.kind.offlineRole,
            title: manifest.title,
            subtitle: manifest.subtitle,
            artwork: manifest.artwork,
            duration: manifest.offlineDuration
        )
    }

    private func rows(for entries: [MediaEntry]) -> [CarPlayRow] {
        CarPlayContent.rows(
            for: entries,
            progress: { [services] in services.progress.progress(for: $0) },
            isDownloaded: { [services] in services.downloads.isDownloaded($0) }
        )
    }

    private func apply(_ rows: [CarPlayRow], to tab: CarPlayTab) {
        rowsByTab[tab] = rows
        refresh(tab)
    }

    private func refresh(_ tab: CarPlayTab) {
        guard let template = templatesByTab[tab] else { return }
        CarPlayTemplates.update(
            template,
            for: tab,
            rows: rowsByTab[tab] ?? [],
            isLoading: loadingTabs.contains(tab),
            footnote: footnote(for: tab),
            delegate: self
        )
    }

    /// A line under a root list saying why the tabs beside it are missing.
    /// Only Resume has one, and only for a listener with a server and
    /// without QuietCast Pro.
    private func footnote(for tab: CarPlayTab) -> String? {
        guard tab == .resume, !browsingUnlocked, !services.servers.configuredKinds.isEmpty else {
            return nil
        }
        return CarPlayContent.libraryLockedMessage
    }

    // MARK: - Playing

    private func play(_ row: CarPlayRow) async {
        // A track chosen inside a downloaded album or playlist starts the whole
        // collection from there. Playing it alone would leave a driver with one
        // track and then silence, which is not what choosing a track in a list
        // means anywhere else in this app.
        if let entries = offlineCollections[row.id],
           let index = entries.firstIndex(where: { $0.id == row.id }) {
            services.prepareForOfflinePlayback()
            await services.player.play(entries: entries, startingAt: index)
            showNowPlaying()
            return
        }

        // Downloaded audio is resolved from disk first, so this works with no
        // server reachable — which in a car is the case that matters. It no
        // longer overwrites `resolveItem` with a downloads-only closure that
        // outlived the tap: `prepareForOfflinePlayback` falls through to the
        // server for anything not on the device, and every other path here
        // replaces it before playing anyway.
        if services.downloads.isDownloaded(row.id) {
            services.prepareForOfflinePlayback()
        } else {
            services.prepareForPlayback()
        }

        guard let entry = entriesByID[row.id]
            ?? services.downloads.manifest(for: row.id)?.asMediaEntry
        else {
            Self.log.error("No entry behind the chosen row")
            return
        }
        await services.player.play(entry: entry)
        showNowPlaying()
    }

    /// Starts a whole list.
    ///
    /// Shuffle picks the starting track as well as rearranging what follows.
    /// `play(entries:startingAt:)` builds a fresh queue and clears the shuffle
    /// flag itself, so setting it first would do nothing — and starting at index
    /// zero regardless would open every "shuffle" on the same track, which is
    /// immediately obvious on a playlist you know. The phone learnt this the
    /// same way.
    /// Starts a whole collection.
    ///
    /// **Takes the entries, not the rows that were drawn.** This used to be
    /// handed `[CarPlayRow]` and resolve them back through `entriesByID`, which
    /// meant it could only ever see what fitted on screen —
    /// `CarPlayContent.maximumRows`, twenty-four — so "Play all" on a 279-track
    /// playlist queued twenty-four of them and stopped, and "Shuffle" drew its
    /// starting index from the same twenty-four. Nothing on a car screen can
    /// show that happening.
    private func playAll(_ entries: [MediaEntry], shuffled: Bool) async {
        let playable = CarPlayContent.playableEntries(from: entries)
        guard !playable.isEmpty else {
            Self.log.error("Play all found nothing playable in the list")
            return
        }

        // A list built from the device resolves from the device — see
        // `AppServices.prepareForOfflinePlayback`. Asked of the entries rather
        // than of the tab, because "Downloaded" is reached from every browse
        // tab and the tab alone cannot say which list is on screen.
        if playable.contains(where: { offlineCollections[$0.id] != nil }) {
            services.prepareForOfflinePlayback()
        } else {
            services.prepareForPlayback()
        }
        let start = shuffled ? Int.random(in: playable.indices) : 0
        await services.player.play(entries: playable, startingAt: start)
        if shuffled {
            services.player.setShuffled(true)
        }
        Self.log.info(
            "Playing \(playable.count, privacy: .public) of \(entries.count, privacy: .public) entries\(shuffled ? ", shuffled" : "", privacy: .public)"
        )
        showNowPlaying()
    }

    /// Pushes Now Playing, unless it is already up.
    ///
    /// `CPNowPlayingTemplate` is a **singleton**, so pushing it a second time
    /// while it is still in the stack is rejected — which is what happens the
    /// moment somebody plays one thing, goes back, and plays another. The audio
    /// would change and the screen would not follow it.
    private func showNowPlaying(caller: String = #function, file: String = #fileID, line: Int = #line) {
        NowPlayingTrace.note("CarPlay showNowPlaying from \(NowPlayingTrace.site(caller, file, line)), stack \(interfaceController.templates.map { String(describing: type(of: $0)) })")
        guard !isStopped else { return }
        // The buttons and Up Next belong to whatever is playing *now*, and the
        // template is a singleton that outlives any one item — so it is brought
        // back into agreement on every play, whether or not it needs pushing.
        let template = CarPlayTemplates.nowPlaying(for: services.player, delegate: self)

        // Nothing to push onto. Auto-resume can finish before `setRoot`'s own
        // completion has run on a cold CarPlay launch, and pushing over an
        // interface controller with no root is how a car ends up on a screen it
        // cannot back out of.
        guard !interfaceController.templates.isEmpty else { return }

        guard !interfaceController.templates.contains(where: { $0 === CPNowPlayingTemplate.shared }) else {
            return
        }

        // Room for Up Next on top. See `CarPlayContent.depthToKeepBeforeNowPlaying`.
        let stack = interfaceController.templates
        let keep = CarPlayContent.depthToKeepBeforeNowPlaying(currentDepth: stack.count)
        if keep < stack.count {
            interfaceController.pop(to: stack[keep - 1], animated: false) { _, error in
                if let error {
                    Self.log.error("Making room for Now Playing failed: \(LogSafe.describe(error), privacy: .public)")
                }
            }
        }
        push(template, what: "Now Playing")
    }

    /// Opens one of a tab's categories — Albums, Artists, Playlists, Authors.
    ///
    /// Uses `LibraryFilter.target`, the same mapping the phone's Library uses,
    /// so the two cannot disagree about what a category means.
    private func openCategory(_ category: CarPlayCategory, in tab: CarPlayTab) async {
        guard case let .filter(filter) = category else {
            openDownloaded(for: tab)
            return
        }

        // **Pushed before the server is consulted, not after.** The guard for a
        // server used to sit above all of this and `return` on a miss, so
        // tapping Albums with the server down produced no push, no message and
        // no spinner — the screen simply did not change. That is reachable in
        // ordinary use: `availableTabs` is built from `configuredKinds` so the
        // bar cannot reshape under a driver, which means a configured but
        // unreachable server shows a tab whose every category was a dead tap.
        let template = CPListTemplate(title: filter.title, sections: [])
        CarPlayTemplates.update(template, for: tab, rows: [], isLoading: true, delegate: self)
        push(template, what: "Push")

        guard let server = services.servers.server(providing: filter.kind) else {
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: [],
                isLoading: false,
                isReachable: false,
                delegate: self
            )
            Self.log.error(
                "\(filter.rawValue, privacy: .public) has no server to ask"
            )
            return
        }

        do {
            let page = try await server.browse(
                BrowseRequest(target: filter.target, offset: 0, limit: CarPlayContent.maximumRows)
            )
            // Unplayed hides what has been listened to, exactly as on the phone.
            let entries = filter.hidesFinished
                ? page.entries.filter { services.progress.progress(for: $0.id)?.isFinished != true }
                : page.entries
            for entry in entries { entriesByID[entry.id] = entry }
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: rows(for: entries),
                isLoading: false,
                delegate: self
            )
            Self.log.info(
                "\(filter.rawValue, privacy: .public): \(entries.count, privacy: .public) row(s)"
            )
        } catch {
            // `isReachable: false`, so this says the server did not answer
            // rather than reporting an empty library. The two want different
            // things from a driver and only one of them is true.
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: [],
                isLoading: false,
                isReachable: false,
                delegate: self
            )
            Self.log.error(
                "\(filter.rawValue, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// Everything on this device for one kind.
    ///
    /// No network at all, and no `await` before the list is on screen — this is
    /// the screen someone opens *because* the signal has gone.
    private func openDownloaded(for tab: CarPlayTab) {
        // The category's own title, which is localised, rather than a second
        // English copy of it.
        let template = CPListTemplate(title: CarPlayCategory.downloaded.title, sections: [])
        fillDownloaded(template, for: tab)

        // Remembered so `refreshDownloadedIfShowing()` can fill it again when a
        // transfer completes. Assigned before the push, not in its completion:
        // a download can land while the animation is still running.
        downloadedTemplate = template
        downloadedTab = tab

        push(template, what: "Push")
    }

    /// Rebuilds the Downloaded screen's rows in place.
    ///
    /// Separated from the push so the same code serves the first draw and every
    /// later refresh — a second implementation of "what belongs on this screen"
    /// is how the two would drift.
    private func fillDownloaded(_ template: CPListTemplate, for tab: CarPlayTab) {
        // Grouped, so a downloaded playlist is one row that opens rather than
        // forty rows that each play one track. See `CarPlayContent.downloaded`.
        let entries = CarPlayContent.downloaded(
            from: services.downloads.manifests,
            kind: tab.requiredKind,
            progress: { [services] in services.progress.progress(for: $0) }
        )

        for entry in entries {
            let members = entry.manifests.map(\.asMediaEntry)
            for member in members { entriesByID[member.id] = member }
            guard entry.isCollection else { continue }
            offlineCollections[entry.id] = members
        }

        let rows = entries.map(\.row)
        CarPlayTemplates.update(
            template,
            for: .downloads,
            rows: rows,
            isLoading: false,
            knownArtwork: { [weak self] row in self?.resolvedArtwork[row.id] },
            delegate: self
        )
        Self.log.info("Downloaded \(tab.rawValue, privacy: .public): \(rows.count, privacy: .public) row(s)")
    }

    /// Called when a download completes or is removed.
    ///
    /// Does nothing unless the Downloaded screen is the one on screen — the
    /// template is `weak`, so a driver who has popped back leaves nothing to
    /// refresh and this becomes a nil check.
    private func refreshDownloadedIfShowing() {
        guard let template = downloadedTemplate, let tab = downloadedTab else { return }
        fillDownloaded(template, for: tab)
    }

    /// Opens a downloaded album, playlist or show — the members of one row on
    /// the Downloaded screen.
    ///
    /// No `await` anywhere: everything shown here came off disk when the screen
    /// above it was built, and this is the screen somebody opens *because* the
    /// signal has gone. `open(_:in:)`, the browsing counterpart, cannot say the
    /// same — it asks a server what is inside.
    private func openOfflineCollection(_ entries: [MediaEntry], title: String, in tab: CarPlayTab) {
        // Every member leads back to the whole, so choosing a track starts the
        // collection from there rather than on its own.
        for entry in entries { offlineCollections[entry.id] = entries }

        let template = CPListTemplate(title: CarPlayContent.trimmed(title), sections: [])
        CarPlayTemplates.update(
            template,
            for: .downloads,
            rows: rows(for: entries),
            isLoading: false,
            // The one place somebody meant to play a collection rather than
            // pick from one — and the row that was missing entirely, which is
            // why a downloaded playlist could not be played at all.
            actions: CarPlayContent.actions(for: entries),
            // The whole collection, not the twenty-four rows drawn from it.
            // A downloaded album is read off the manifests with no server cap
            // at all, so this was the list most likely to exceed the display
            // limit and least likely to be noticed doing it.
            actionEntries: entries,
            delegate: self
        )
        push(template, what: "Push")
        Self.log.info(
            "Downloaded collection: \(entries.count, privacy: .public) row(s)"
        )
    }

    /// Opens a list: a podcast show's episodes, an album's tracks.
    private func open(_ row: CarPlayRow, in tab: CarPlayTab) async {
        // The entry is this app's own bookkeeping — a row with nothing behind
        // it is a programming error, not a server that went away — so this one
        // stays above the push. The *server* check does not; see below.
        guard let entry = entriesByID[row.id] else {
            Self.log.error("No entry behind the row being opened")
            return
        }

        let target: BrowseRequest.Target? = switch entry.role {
        case .album: .album(id: entry.id.remoteID)
        case .podcast: .podcast(id: entry.id.remoteID)
        case .artist: .artist(id: entry.id.remoteID)
        case .author: .author(id: entry.id.remoteID)
        case .series: .seriesBooks(id: entry.id.remoteID)
        case .playlist: .playlist(id: entry.id.remoteID)
        case .book, .track, .episode: nil
        }
        guard let target else { return }

        let template = CPListTemplate(title: CarPlayContent.trimmed(entry.title), sections: [])
        CarPlayTemplates.update(template, for: tab, rows: [], isLoading: true, delegate: self)
        push(template, what: "Push")

        guard let server = services.servers.server(providing: entry.id.kind) else {
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: [],
                isLoading: false,
                isReachable: false,
                delegate: self
            )
            Self.log.error("Nothing to open this from; no server for its kind")
            return
        }

        do {
            // **`maximumPlayableEntries`, not `maximumRows`.** The rows a driver
            // reads are truncated by `rows(for:)` on the way to the screen; what
            // "Play all" queues is the whole collection, and asking for only
            // twenty-four of it is what made that action silently play a prefix.
            // These endpoints are unpaged server-side for Subsonic and one
            // request either way for Audiobookshelf, so the larger limit costs
            // nothing extra.
            let page = try await server.browse(
                BrowseRequest(
                    target: target,
                    offset: 0,
                    limit: CarPlayContent.maximumPlayableEntries
                )
            )
            for child in page.entries { entriesByID[child.id] = child }
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: rows(for: page.entries),
                isLoading: false,
                // Opening an album or a playlist is the one place someone meant
                // to play a collection rather than pick from one.
                actions: CarPlayContent.actions(for: page.entries),
                actionEntries: page.entries,
                delegate: self
            )
            Self.log.info(
                """
                Opened a collection: \(page.entries.count, privacy: .public) entries, \
                \(min(page.entries.count, CarPlayContent.maximumRows), privacy: .public) shown
                """
            )
        } catch {
            CarPlayTemplates.update(
                template,
                for: tab,
                rows: [],
                isLoading: false,
                isReachable: false,
                delegate: self
            )
            Self.log.error(
                "Opening \(entry.title, privacy: .private) failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }
}

// MARK: - Now Playing

extension CarPlayCoordinator: CarPlayNowPlayingDelegate {

    func toggleShuffle() {
        Self.log.info("Now Playing button: shuffle")
        services.player.setShuffled(!services.player.isShuffled)
        refreshNowPlaying()
    }

    func cycleRepeat() {
        Self.log.info("Now Playing button: repeat")
        services.player.repeatMode = switch services.player.repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
        refreshNowPlaying()
    }

    /// Steps through the presets the phone offers, wrapping at the end.
    ///
    /// A slider would be unusable at the wheel, so the car gets the same one
    /// button it always had — but `nextPreset` finds the next preset *above*
    /// the current speed rather than looking the current speed up in the list.
    /// Now that the phone can set 1.35×, a lookup would find nothing and the
    /// car's speed button would silently do nothing for anyone who had used the
    /// slider.
    func cycleSpeed() {
        Self.log.info("Now Playing button: speed")
        services.player.setSpeed(services.player.speed.nextPreset())
        refreshNowPlaying()
    }

    func jumpToQueueSlot(at entryIndex: Int) {
        Task { await services.player.jumpToQueueEntry(at: entryIndex) }
    }

    /// Now Playing is about to be on the car's screen, whoever put it there.
    ///
    /// The buttons are configured on every appearance, which writes nothing
    /// when they are already right (C9). The cover is handed over again once
    /// per connection, the first time Now Playing appears: `start()` already
    /// did, but a car still setting itself up when that ran may not have been
    /// listening yet, and once is enough after that, because a cover that
    /// changes while the car is connected reaches it the ordinary way.
    private func nowPlayingWillAppear() {
        guard !isStopped else { return }
        refreshNowPlaying()
        guard !hasRepublishedOnAppear else { return }
        hasRepublishedOnAppear = true
        services.player.republishNowPlaying()
    }

    /// Rebuilds the buttons after one of them has changed something, so a
    /// shuffle that is now on does not still read as off.
    private func refreshNowPlaying(caller: String = #function, file: String = #fileID, line: Int = #line) {
        NowPlayingTrace.note("CarPlay refreshNowPlaying from \(NowPlayingTrace.site(caller, file, line))")
        CarPlayTemplates.configure(
            CPNowPlayingTemplate.shared,
            for: services.player,
            delegate: self
        )
    }
}

extension CarPlayCoordinator: CPNowPlayingTemplateObserver {

    /// `Task { @MainActor }`, **not `MainActor.assumeIsolated`**.
    ///
    /// `assumeIsolated` is an assertion: it calls `dispatch_assert_queue`, and
    /// when the assumption is wrong it traps and kills the process rather than
    /// hopping. So it is only allowed where the *registration* guarantees the
    /// queue — every other use in this app passes `queue: .main` when it
    /// registers. `CPNowPlayingTemplate.addObserver(_:)` takes no queue, and
    /// `CPNowPlayingTemplateObserver` carries no isolation in the SDK: unlike
    /// the template classes, which are annotated `NS_SWIFT_UI_ACTOR` via
    /// `CARPLAY_TEMPLATE_UI_ACTOR`, the observer protocol is declared plain in
    /// `CPNowPlayingTemplate.h` and named nowhere in `CarPlay.apinotes`. That is
    /// the same shape as the `BGTaskScheduler` registration that killed the
    /// TestFlight build half a second into every background launch — a fact
    /// assumed rather than named — and the cost of being wrong here is a crash
    /// in a car, on a tap, in front of a reviewer.
    ///
    /// Hopping instead of asserting costs one runloop turn before a template is
    /// pushed, which is not perceptible on a button press.
    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let slots = services.player.queue.upNextSlots
            guard !slots.isEmpty else { return }
            push(CarPlayTemplates.upNext(slots: slots, delegate: self), what: "Up next")
        }
    }
}

extension CarPlayCoordinator: CarPlayTemplateDelegate {
    /// **One selection at a time.**
    ///
    /// `CPListItem`'s handler calls `completion()` immediately — that is the
    /// correct contract, it means "I have taken this tap" — so the head unit is
    /// happy to accept another straight away, and a capacitive screen on a
    /// bumpy road is exactly where a second one comes from. Two overlapping
    /// `play(entries:startingAt:)` calls is the interleaving `snapshot`'s own
    /// `item.id == queue.current?.id` guard exists for and that
    /// `AppServices.resume` serialises against: `play` assigns the queue
    /// synchronously and then awaits a resolve, so two of them can leave the
    /// queue describing one thing and the loaded item another.
    ///
    /// Ignoring rather than replacing, because a driver double-tapping means
    /// *the same row twice*, not a different one — and the guard is here, at
    /// the one choke point every selection goes through, rather than repeated
    /// in `play`, `playAll` and `openOfflineCollection`. Same rule as §3.40.
    func didSelect(_ row: CarPlayRow, in tab: CarPlayTab) {
        guard selection == nil else {
            Self.log.info("Ignoring a second tap while one is still being handled")
            return
        }
        selection = Task { [weak self] in
            defer { self?.selection = nil }
            guard let self else { return }
            if row.isPlayable {
                await play(row)
            } else if let entries = offlineCollections[row.id] {
                // Checked before `open`, which asks a server what is inside.
                // This one already knows, from disk.
                openOfflineCollection(entries, title: row.title, in: tab)
            } else {
                await open(row, in: tab)
            }
        }
    }

    func didSelect(category: CarPlayCategory, in tab: CarPlayTab) {
        Task { await openCategory(category, in: tab) }
    }

    func didSelect(action: CarPlayListAction, entries: [MediaEntry], in tab: CarPlayTab) {
        Task { await playAll(entries, shuffled: action == .shuffle) }
    }

    /// Resolves a cover for a row, at the size this head unit actually draws.
    ///
    /// Subsonic addresses art by an opaque token in a different identifier space
    /// from entity IDs, so the URL has to come from the adapter rather than be
    /// built here. Downloaded items answer from disk, which is what makes covers
    /// appear in a tunnel.
    func artwork(for row: CarPlayRow) async -> UIImage? {
        let url: URL?
        switch row.artwork {
        case let .url(value), let .local(value):
            url = value
        case let .remote(id):
            url = try? await services.servers.server(providing: id.kind)?
                .artworkURL(for: id, size: 240)
        case .none:
            url = services.downloads.manifest(for: row.id)?.displayArtworkURL
        }

        guard let url else { return nil }
        let size = CarPlayTemplates.imageSize
        let image = try? await ArtworkCache.shared.image(
            for: url,
            maxPixelSize: max(size.width, size.height) * 3
        )

        // Remembered so a screen that rebuilds its rows — see
        // `refreshDownloadedIfShowing()` — sets this synchronously rather than
        // starting the whole resolve again. Bounded by dropping the lot rather
        // than evicting one: this is a cache of convenience for one drive, and
        // an LRU here would be more machinery than the problem deserves.
        if let image {
            if resolvedArtwork.count >= Self.maximumRememberedCovers {
                resolvedArtwork.removeAll(keepingCapacity: true)
            }
            resolvedArtwork[row.id] = image
        }
        return image
    }
}
// MARK: - Which screens the car shows

extension CarPlayCoordinator: CPInterfaceControllerDelegate {
    nonisolated func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
        NowPlayingTrace.note("car: \(String(describing: type(of: aTemplate))) will appear")
        // Not part of the trace. **The car shows Now Playing by routes this
        // app never sees**: the system's own Now Playing button, the
        // dashboard. That is how the developer reached it on 2026-10-04, and
        // nothing had configured it. A hop rather than `assumeIsolated`, for
        // the reason on the `CPNowPlayingTemplateObserver` extension below.
        guard aTemplate is CPNowPlayingTemplate else { return }
        Task { @MainActor [weak self] in self?.nowPlayingWillAppear() }
    }
    nonisolated func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        NowPlayingTrace.note("car: \(String(describing: type(of: aTemplate))) did appear")
    }
    nonisolated func templateWillDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        NowPlayingTrace.note("car: \(String(describing: type(of: aTemplate))) will disappear")
    }
    nonisolated func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        NowPlayingTrace.note("car: \(String(describing: type(of: aTemplate))) did disappear")
    }
}
#endif
