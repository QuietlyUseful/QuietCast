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
    /// The Up Next list on screen, if one is. See `jumpToQueueSlot`.
    private weak var upNextTemplate: CPListTemplate?
    private let services: AppServices

    private var templatesByTab: [CarPlayTab: CPListTemplate] = [:]
    private var rowsByTab: [CarPlayTab: [CarPlayRow]] = [:]
    /// The covers under each browse tab's buttons, once its server has
    /// answered (1.3 F7). Kept so a root rebuilt mid-drive, when Pro changes
    /// or a tab appears, is drawn with them rather than bare.
    private var shelvesByTab: [CarPlayTab: CarPlayShelf] = [:]
    /// Which tabs the root was built with, so it is only rebuilt when the set
    /// actually changes.
    private var rootTabs: [CarPlayTab] = []
    /// The Resume list that has been on screen once, and the reload started
    /// by its coming back: see `resumeWillAppear`.
    private var resumeHasAppeared: ObjectIdentifier?
    private var resumeReload: Task<Void, Never>?
    /// What the car lists and what a choice plays (`CarLibrary`), shared with
    /// Android Auto: Resume, categories, downloads, collections, and the
    /// entries behind every row. This file draws it.
    private let library: CarLibrary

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
    private var resolvedArtwork: [String: UIImage] = [:]

    /// A remembered cover's key. A list row's cover is kept under the id
    /// alone (`side: nil`); a larger one, for a card or a header, under its
    /// size too, so a small cover is never handed to a large slot.
    private static func artworkKey(_ id: MediaID, side: CGFloat?) -> String {
        guard let side, side > CarPlayTemplates.listSide else { return id.description }
        return "\(id.description)@\(Int(side))"
    }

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
        self.library = CarLibrary(services: services)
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
    /// and with it its `CarLibrary`, and every row image it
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
        resumeReload?.cancel()
        library.stopWatchingServers()
        library.onServerLineChanged = nil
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
    /// intent and the machinery for it already existed — a loading state,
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
        watchFailures()
        // "Can't reach your server" under Resume, while that is so (§3.109).
        // The decision and its patience are `CarLibrary`'s; this draws it.
        library.onServerLineChanged = { [weak self] in
            guard let self, !self.isStopped else { return }
            Self.log.info("Resume's server line: \(self.library.saysServerUnreachable ? "shown" : "gone", privacy: .public)")
            self.refresh(.resume)
        }
        library.watchServers()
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
            let decision = await services.resume(for: .carConnected)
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
                    isLoading: false,
                    footnote: footnote(for: tab),
                    delegate: self
                )
                : CarPlayTemplates.tabRoot(
                    for: tab,
                    shelf: shelvesByTab[tab],
                    delegate: self
                )
            templatesByTab[tab] = template
            return template
        }

        guard !templates.isEmpty else {
            // Nothing connected and nothing downloaded. A single honest screen
            // beats an empty tab bar.
            // The app's name is the one title that never translates.
            let empty = CPListTemplate(title: "QuietCast", sections: [])
            let message = CPListItem(
                text: library.emptyRootMessage,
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
        // From local state only (`CarLibrary.tabs`), so the bar cannot
        // reshape under a driver once the servers reply; the head unit's own
        // ceiling, since exceeding it drops tabs silently.
        library.tabs(limit: CPTabBarTemplate.maximumTabCount)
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

    /// Something chosen in the car would not play, and the car said nothing:
    /// Now Playing came up and stayed silent (§3.99).
    private func watchFailures() {
        withObservationTracking {
            _ = services.player.failureCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped else { return }
                self.showFailure()
                self.watchFailures()
            }
        }
    }

    private func showFailure() {
        guard let reason = services.player.status.failureReason,
              interfaceController.presentedTemplate == nil
        else { return }
        let dismiss = CPAlertAction(title: String(localized: "OK"), style: .default) { [weak self] _ in
            Task { @MainActor in
                self?.interfaceController.dismissTemplate(animated: true) { _, _ in }
            }
        }
        // With a completion handler, always: without one a refusal is an
        // exception rather than an answer.
        interfaceController.presentTemplate(
            CPAlertTemplate(titleVariants: [reason], actions: [dismiss]),
            animated: true
        ) { presented, _ in
            if !presented { Self.log.error("The car would not show why playback failed") }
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
        await loadShelves()
    }

    /// The covers under each browse tab's buttons. After Resume, which is
    /// what the drive starts with; one request per tab, each tab filled in
    /// as its own server answers. A tab whose shelf does not arrive is
    /// complete without it.
    private func loadShelves() async {
        for tab in rootTabs where tab.libraryTab != nil {
            guard let shelf = await library.shelf(for: tab) else { continue }
            guard !Task.isCancelled, !isStopped else { return }
            shelvesByTab[tab] = shelf
            guard let template = templatesByTab[tab] else { continue }
            CarPlayTemplates.updateTabRoot(template, for: tab, shelf: shelf, delegate: self)
            Self.log.info("Shelf \(tab.rawValue, privacy: .public): \(shelf.rows.count, privacy: .public) cover(s)")
        }
    }

    /// Resume, built by the same store and the same rules as the phone's Home
    /// (`CarLibrary.refreshResume`).
    private func loadResume() async {
        let listing = await library.refreshResume()
        guard !Task.isCancelled else { return }
        apply(listing.rows, to: .resume)
    }

    /// Resume again, as its list comes back on screen: from Now Playing,
    /// from a list that was pushed, from another tab.
    ///
    /// **It was read once, as the car connected** (developer's iPhone,
    /// 2026-12-26, §3.109). An hour into a drive it still said what was left
    /// of each thing when the engine started, still offered an episode that
    /// had since been heard to the end, and did not have the book begun from
    /// the Books tab. Not the first showing of a list, which is the
    /// connection's own load arriving; and nothing is handed to the car
    /// unless a row has changed.
    private func resumeWillAppear(_ shown: ObjectIdentifier) {
        guard !isStopped, let resume = templatesByTab[.resume], ObjectIdentifier(resume) == shown else { return }
        guard resumeHasAppeared == shown else {
            resumeHasAppeared = shown
            return
        }
        resumeReload?.cancel()
        // What the phone has recorded since, at once: with no signal and a
        // position owed to the server, the servers' answer is two minutes away.
        showResumeIfChanged(library.resumeAsKnown().rows)
        resumeReload = Task { [weak self] in
            guard let self else { return }
            let listing = await self.library.refreshResume()
            guard !Task.isCancelled, !self.isStopped else { return }
            self.showResumeIfChanged(listing.rows)
        }
    }

    private func showResumeIfChanged(_ rows: [CarPlayRow]) {
        guard rows != rowsByTab[.resume] else { return }
        Self.log.info("Resume again: \(rows.count, privacy: .public) item(s), changed since it was last shown")
        rowsByTab[.resume] = rows
        if rootTabs != availableTabs { setRoot() } else { refresh(.resume) }
    }

    /// Resume from the device alone, before any server has answered.
    private func loadOffline(_ tab: CarPlayTab) {
        guard case .resume = tab else { return }
        apply(library.resumeFromDevice().rows, to: tab)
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
            isLoading: false,
            footnote: footnote(for: tab),
            delegate: self
        )
    }

    /// The one line under a root list. Only Resume has one: that the server
    /// cannot be reached, or why the tabs beside it are missing
    /// (`CarLibrary.resumeFootnote`).
    private func footnote(for tab: CarPlayTab) -> String? {
        tab == .resume ? library.resumeFootnote : nil
    }

    // MARK: - Playing

    /// A row that plays (`CarLibrary.play`): a track inside a downloaded
    /// collection starts the collection from there, and downloaded audio
    /// resolves from disk, so this works with no server.
    private func play(_ row: CarPlayRow) async {
        guard await library.play(row.id) else {
            Self.log.error("No entry behind the chosen row")
            return
        }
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
        guard await library.playAll(entries, shuffled: shuffled) else {
            Self.log.error("Play all found nothing playable in the list")
            return
        }
        Self.log.info(
            "Playing \(CarPlayContent.playableEntries(from: entries).count, privacy: .public) of \(entries.count, privacy: .public) entries\(shuffled ? ", shuffled" : "", privacy: .public)"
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

        // What the server said, or that it did not answer
        // (`CarLibrary.listing`): `isReachable: false` says so rather than
        // reporting an empty library, which wants something different from a
        // driver and is not true.
        let listing = await library.listing(for: .category(tab, category))
        CarPlayTemplates.update(
            template,
            for: tab,
            rows: listing.rows,
            isLoading: false,
            isReachable: listing.isReachable,
            delegate: self
        )
        Self.log.info(
            "\(filter.rawValue, privacy: .public): \(listing.rows.count, privacy: .public) row(s)\(listing.isReachable ? "" : ", unreachable", privacy: .public)"
        )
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
        // forty rows that each play one track (`CarLibrary.downloaded`).
        let rows = library.downloaded(for: tab).rows
        CarPlayTemplates.update(
            template,
            for: .downloads,
            rows: rows,
            isLoading: false,
            knownArtwork: { [weak self] row in self?.resolvedArtwork[Self.artworkKey(row.id, side: nil)] },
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

    /// Opens a downloaded album, playlist or show: the members of one row on
    /// the Downloaded screen, from the device, with no network.
    private func openOfflineCollection(_ node: CarLibrary.Node, title: String, in tab: CarPlayTab) async {
        let listing = await library.listing(for: node)
        let template = CPListTemplate(title: CarPlayContent.trimmed(title), sections: [])
        CarPlayTemplates.update(
            template,
            for: .downloads,
            rows: listing.rows,
            isLoading: false,
            // The one place somebody meant to play a collection rather than
            // pick from one, over the whole collection, not the rows drawn.
            actions: listing.actions,
            actionEntries: listing.actionEntries,
            delegate: self
        )
        push(template, what: "Push")
        Self.log.info("Downloaded collection: \(listing.rows.count, privacy: .public) row(s)")
    }

    /// Opens a list from its server: a show's episodes, an album's tracks.
    ///
    /// **Pushed before the server is consulted**, so a tap with the server
    /// down still lands on a screen that says so.
    private func open(_ row: CarPlayRow, node: CarLibrary.Node, in tab: CarPlayTab) async {
        let template = CPListTemplate(title: CarPlayContent.trimmed(row.title), sections: [])
        CarPlayTemplates.update(template, for: tab, rows: [], isLoading: true, delegate: self)
        push(template, what: "Push")

        let listing = await library.listing(for: node)
        CarPlayTemplates.update(
            template,
            for: tab,
            rows: listing.rows,
            isLoading: false,
            isReachable: listing.isReachable,
            actions: listing.actions,
            actionEntries: listing.actionEntries,
            header: listing.header,
            delegate: self
        )
        Self.log.info(
            "Opened a collection: \(listing.actionEntries.count, privacy: .public) entries, \(listing.rows.count, privacy: .public) shown"
        )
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
        // Core's cycle (`PlayerDisplay.nextRepeatMode`), as the phone's player
        // and Android Auto use; this was a copy of it.
        services.player.repeatMode = PlayerDisplay.nextRepeatMode(after: services.player.repeatMode)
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

    /// Jumps, then goes back to Now Playing.
    ///
    /// The Up Next list is built once, when it is pushed. Left on screen
    /// after a jump it went on showing the queue as it had been, the chosen
    /// row still lit, with rows above it that were now behind the playhead
    /// (CarPlay Simulator, 2026-11-14). The driver chose something to hear;
    /// Now Playing is where that is shown.
    func jumpToQueueSlot(at entryIndex: Int) {
        Task {
            await services.player.jumpToQueueEntry(at: entryIndex)
            guard !isStopped, let list = upNextTemplate, interfaceController.topTemplate === list else { return }
            interfaceController.popTemplate(animated: true) { _, error in
                if let error {
                    Self.log.error("Leaving Up next failed: \(LogSafe.describe(error), privacy: .public)")
                }
            }
        }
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
            let list = CarPlayTemplates.upNext(slots: slots, delegate: self)
            upNextTemplate = list
            push(list, what: "Up next")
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
            } else if let node = library.node(opening: row, in: tab) {
                // A downloaded collection is listed from disk; anything else
                // asks its server what is inside.
                if case .collection = node {
                    await openOfflineCollection(node, title: row.title, in: tab)
                } else {
                    await open(row, node: node, in: tab)
                }
            } else {
                Self.log.error("No entry behind the row being opened")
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
    func artwork(_ artwork: ArtworkRef, for id: MediaID, side: CGFloat) async -> UIImage? {
        let key = Self.artworkKey(id, side: side)
        if let known = resolvedArtwork[key] { return known }
        let url: URL?
        switch artwork {
        case let .url(value), let .local(value):
            url = value
        case let .remote(cover):
            // A card or a header is drawn several times the size of a row's
            // cover, so it asks the server for more of it.
            url = try? await services.servers.server(providing: cover.kind)?
                .artworkURL(for: cover, size: side > CarPlayTemplates.listSide ? 600 : 240)
        case .none:
            url = services.downloads.manifest(for: id)?.displayArtworkURL
        }

        guard let url else { return nil }
        let image = try? await ArtworkCache.shared.image(
            for: url,
            maxPixelSize: side * 3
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
            resolvedArtwork[key] = image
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
        guard aTemplate is CPNowPlayingTemplate else {
            // Which list, by identity: a template is not something to carry
            // across to the main actor.
            let shown = ObjectIdentifier(aTemplate)
            Task { @MainActor [weak self] in self?.resumeWillAppear(shown) }
            return
        }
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
