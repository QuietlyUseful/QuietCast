import Foundation
import Observation

/// Something QuietCast Pro unlocks.
public enum ProFeature: String, Sendable, CaseIterable, Identifiable {
    /// Keeping as much as you like on the device.
    case downloads
    /// New podcast episodes fetched as they come out.
    case automaticDownloads
    /// The whole library in the car, not only what was already playing.
    case carPlayLibrary

    public var id: String { rawValue }
}

/// Who has paid, and what a free listener has left.
///
/// The split, which is the one promised on the App Store page. **It lives
/// here and nowhere else**: `isUnlocked(_:)` is the only place that decides,
/// so changing what Pro means is a change to one function and its tests.
///
/// - **Free, for good:** connecting both servers and streaming everything on
///   them, on the phone, the lock screen, AirPlay and the Watch; the queue,
///   search, playlists, favourites, lyrics, bookmarks, the sleep timer, Siri,
///   new-episode notifications; and in the car, carrying on with whatever was
///   playing.
/// - **Pro, bought once:** downloads without limit, automatic downloads of
///   new episodes and of what is next to hear, and browsing the whole library from CarPlay.
/// - **To try first:** the first three downloads are free. Offline listening
///   is the thing most people are paying for, and whether it works with
///   *their* server is a fair question to have answered before being asked
///   for money. One download is one thing asked for (an album, a playlist, a
///   book, an episode), however many files it turns out to be.
///
/// **Nothing already on the device is ever locked.** A download made on the
/// free allowance, or while Pro was owned and later refunded, keeps playing
/// and can always be removed. Only starting a new one is asked about.
@MainActor
@Observable
public final class ProStore {

    public enum PurchaseState: Sendable, Equatable {
        case idle
        case working
        /// The App Store is waiting on a parent or a bank.
        case pending
        case failed
        /// A restore went through and found no earlier purchase.
        case nothingToRestore
    }

    /// Downloads a free listener may start before being asked for Pro.
    public nonisolated static let freeDownloads = 3

    public private(set) var isPro = false
    public private(set) var product: ProProduct?
    public private(set) var state: PurchaseState = .idle
    /// Whether the App Store has been asked for the product and did not
    /// return it, so a paywall can say so rather than show a button with no
    /// price for ever.
    public private(set) var productUnavailable = false

    /// Downloads started on the free allowance.
    public private(set) var freeDownloadsUsed: Int

    @ObservationIgnored private let purchases: any PurchaseProviding
    @ObservationIgnored private let defaults: any KeyValueStore
    @ObservationIgnored private var listener: Task<Void, Never>?

    private static let usedKey = "quietcast.pro.freeDownloadsUsed"
    private static let introducedKey = "quietcast.pro.introductionOffered"
    private static let ownedKey = "quietcast.pro.lastKnownOwned"

    public init(purchases: any PurchaseProviding, defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.purchases = purchases
        self.defaults = defaults
        freeDownloadsUsed = max(0, defaults.integer(forKey: Self.usedKey))
        // What the App Store said last time, so an owner is not shown locks
        // for the moment it takes to ask again, and so a car that connects
        // before anything else has run draws the right tabs at once. It is
        // only ever a starting point: `start()` asks, and the answer replaces
        // this.
        isPro = defaults.bool(forKey: Self.ownedKey)
    }

    public var freeDownloadsLeft: Int { max(0, Self.freeDownloads - freeDownloadsUsed) }

    /// The whole of what Pro means.
    public func isUnlocked(_ feature: ProFeature) -> Bool {
        if isPro { return true }
        switch feature {
        case .downloads: return freeDownloadsLeft > 0
        case .automaticDownloads, .carPlayLibrary: return false
        }
    }

    /// Whether a new download may start, for `DownloadManager.admits`.
    ///
    /// The podcast sweep is not allowed to spend the free allowance: three
    /// downloads a listener chose are a trial, three the app chose for them
    /// overnight are not.
    public func admitsDownload(from source: DownloadRequestSource) -> Bool {
        switch source {
        case .listener: isUnlocked(.downloads)
        case .automatic: isUnlocked(.automaticDownloads)
        }
    }

    /// Whether new episodes are downloaded with nobody asking: the listener's
    /// own switch, and Pro to honour it.
    ///
    /// One answer, here, because three places ask (the sweep, the Podcasts
    /// screen and the line under Podcasts in Settings) and the switch can be
    /// left on by a listener whose Pro was later refunded. A copy that read
    /// only the switch would have Settings saying "Download new episodes"
    /// over a phone that downloads nothing.
    public func downloadsNewEpisodes(defaults: any KeyValueStore = PlatformDefaults.standard) -> Bool {
        isUnlocked(.automaticDownloads) && defaults.bool(forKey: PreferenceKey.autoDownloadsNewEpisodes)
    }

    /// Whether what is next is kept downloaded (`NextListen`): the same two
    /// halves, for the same reason.
    public func keepsNextListen(defaults: any KeyValueStore = PlatformDefaults.standard) -> Bool {
        isUnlocked(.automaticDownloads) && defaults.bool(forKey: PreferenceKey.keepsNextListen)
    }

    /// Call when something a free listener asked for has actually been queued.
    public func recordFreeDownload() {
        guard !isPro, freeDownloadsUsed < Self.freeDownloads else { return }
        freeDownloadsUsed += 1
        defaults.set(freeDownloadsUsed, forKey: Self.usedKey)
    }

    // MARK: - Saying so (1.1)

    /// How many free downloads to mention when one starts, or nil for an
    /// owner, who has no allowance to count.
    public var freeDownloadsToMention: Int? {
        isPro ? nil : freeDownloadsLeft
    }

    /// Whether to show Pro once, after a new listener's first server has
    /// connected: the moment their own library has just appeared, rather
    /// than a price before they know the app works with their server.
    ///
    /// Asks the App Store first, so an owner reinstalling is not offered what
    /// they own. Once only, whatever the answer: "Not now" is an answer.
    public func shouldIntroduce(hasServer: Bool) async -> Bool {
        guard hasServer, !defaults.bool(forKey: Self.introducedKey) else { return false }
        await refresh()
        return !isPro
    }

    public func markIntroduced() {
        defaults.set(true, forKey: Self.introducedKey)
    }

    /// Asks the App Store who owns what, and keeps asking when it changes.
    public func start() async {
        await refresh()
        if listener == nil {
            let stream = purchases.changes()
            listener = Task { [weak self] in
                for await _ in stream {
                    await self?.refresh()
                }
            }
        }
        await loadProduct()
    }

    /// Fetches the price, unless it is already known. Worth calling again
    /// wherever the price is shown: a first try with no connection leaves it
    /// blank.
    public func loadProduct() async {
        guard product == nil else { return }
        do {
            product = try await purchases.product()
            productUnavailable = false
        } catch {
            productUnavailable = true
        }
    }

    public func refresh() async {
        let owned = await purchases.ownsPro()
        if owned != isPro { isPro = owned }
        defaults.set(owned, forKey: Self.ownedKey)
    }

    // MARK: - What the paywall says
    //
    // Decided in iOS's `ProContent` until Android needed the same answers.

    /// The benefits in the order a paywall lists them: the one the listener
    /// was reaching for first.
    public nonisolated static func features(leading reason: ProFeature?) -> [ProFeature] {
        guard let reason else { return ProFeature.allCases }
        return [reason] + ProFeature.allCases.filter { $0 != reason }
    }

    /// Whether the paywall says the free downloads are spent: only when a
    /// refused download raised it, so the paywall reached from Settings does
    /// not open on a reproach.
    public func saysAllowanceSpent(reaching reason: ProFeature?) -> Bool {
        !isPro && reason == .downloads && freeDownloadsLeft == 0
    }

    /// What there is to say about the last attempt, if anything.
    public enum Notice: Sendable, Equatable {
        case failed
        case pending
        case nothingToRestore
        /// No price, because the store could not be asked.
        case storeUnreachable
    }

    public var notice: Notice? {
        switch state {
        case .failed: .failed
        case .pending: .pending
        case .nothingToRestore: .nothingToRestore
        case .idle, .working: productUnavailable && product == nil ? .storeUnreachable : nil
        }
    }

    /// Whether "Unlock Pro" can be pressed (pre-submission hardening AR10).
    ///
    /// Only once the App Store has said what it costs. The button was
    /// enabled, with no price on it, whenever the product had not loaded,
    /// which is exactly what a reviewer sees when the purchase is not yet
    /// attached to the version: a button to buy something at a price the app
    /// never stated.
    public var canPurchase: Bool {
        !isPro && product != nil && state != .working
    }

    public func purchase() async {
        guard state != .working, product != nil else { return }
        state = .working
        do {
            switch try await purchases.purchase() {
            case .purchased:
                await refresh()
                state = .idle
            case .cancelled:
                state = .idle
            case .pending:
                state = .pending
            }
        } catch {
            state = .failed
        }
    }

    public func restore() async {
        guard state != .working else { return }
        state = .working
        do {
            try await purchases.restore()
            await refresh()
            // Saying nothing here reads as the button being broken.
            state = isPro ? .idle : .nothingToRestore
        } catch PurchaseError.cancelled {
            await refresh()
            state = .idle
        } catch {
            await refresh()
            state = isPro ? .idle : .failed
        }
    }

    /// For a test that is not about purchases and must not be refused
    /// anything: owned from the first line, with no wait for `start()`.
    func assumeOwnedForTesting() {
        isPro = true
    }

    /// Clears a message about the last attempt once it has been seen.
    public func dismissError() {
        if state == .failed || state == .nothingToRestore { state = .idle }
    }
}
