import Foundation
import Testing
@testable import QuietCastCore

/// What QuietCast Pro means, and who has it.
///
/// Everything here runs against `FakePurchases`. That the real App Store
/// behaves the way the fake says it does is `StoreKitPurchaseTests`' job.
@Suite("QuietCast Pro: who has paid, and what a free listener has left")
@MainActor
struct ProStoreTests {

    private func freshDefaults() -> any KeyValueStore {
        TestDefaults.named("quietcast.tests.pro.\(UUID().uuidString)")
    }

    private func makeStore(
        _ purchases: FakePurchases = FakePurchases(),
        defaults: any KeyValueStore? = nil
    ) -> ProStore {
        ProStore(purchases: purchases, defaults: defaults ?? freshDefaults())
    }

    // MARK: - The split

    @Test("A new listener is free, with three downloads to try")
    func startsFree() async {
        let store = makeStore()
        await store.start()

        #expect(!store.isPro)
        #expect(store.freeDownloadsLeft == 3)
        #expect(store.isUnlocked(.downloads))
        #expect(!store.isUnlocked(.automaticDownloads))
        #expect(!store.isUnlocked(.carPlayLibrary))
    }

    @Test("The fourth download is the one that asks for Pro")
    func allowanceRunsOut() async {
        let store = makeStore()
        await store.start()

        for used in 1...3 {
            #expect(store.admitsDownload(from: .listener), "download \(used) was refused")
            store.recordFreeDownload()
        }
        #expect(store.freeDownloadsLeft == 0)
        #expect(!store.admitsDownload(from: .listener))
        #expect(!store.isUnlocked(.downloads))
    }

    /// Three downloads a listener chose are a trial. Three the app chose for
    /// them overnight are not.
    @Test("The podcast sweep is never admitted on the free allowance")
    func sweepNeedsPro() async {
        let store = makeStore()
        await store.start()

        #expect(store.freeDownloadsLeft == 3)
        #expect(!store.admitsDownload(from: .automatic))
    }

    @Test("Free downloads already used are still used after a relaunch")
    func allowanceSurvivesRelaunch() async {
        let defaults = freshDefaults()
        let first = makeStore(defaults: defaults)
        first.recordFreeDownload()
        first.recordFreeDownload()

        let relaunched = makeStore(defaults: defaults)
        #expect(relaunched.freeDownloadsUsed == 2)
        #expect(relaunched.freeDownloadsLeft == 1)
    }

    @Test("The allowance never counts past three, however often it is recorded")
    func allowanceIsBounded() {
        let store = makeStore()
        for _ in 0..<10 { store.recordFreeDownload() }
        #expect(store.freeDownloadsUsed == 3)
        #expect(store.freeDownloadsLeft == 0)
    }

    // MARK: - Buying

    @Test("Buying unlocks everything, and a download no longer spends anything")
    func buying() async {
        let store = makeStore()
        await store.start()
        store.recordFreeDownload()
        store.recordFreeDownload()
        store.recordFreeDownload()
        #expect(!store.admitsDownload(from: .listener))

        await store.purchase()

        #expect(store.isPro)
        #expect(store.state == .idle)
        for feature in ProFeature.allCases {
            #expect(store.isUnlocked(feature), "\(feature) stayed locked")
        }
        #expect(store.admitsDownload(from: .listener))
        #expect(store.admitsDownload(from: .automatic))

        // An owner's downloads are not counted against anything.
        let used = store.freeDownloadsUsed
        store.recordFreeDownload()
        #expect(store.freeDownloadsUsed == used)
    }

    @Test("Backing out of the purchase sheet is not a failure")
    func cancelling() async {
        let purchases = FakePurchases()
        purchases.set(.cancelled)
        let store = makeStore(purchases)
        await store.start()

        await store.purchase()

        #expect(!store.isPro)
        #expect(store.state == .idle)
    }

    @Test("A purchase waiting on a parent says so, and unlocks when it is approved")
    func pendingThenApproved() async throws {
        let purchases = FakePurchases()
        purchases.set(.pending)
        let store = makeStore(purchases)
        await store.start()

        await store.purchase()
        #expect(store.state == .pending)
        #expect(!store.isPro)

        // The approval arrives outside the app.
        purchases.setOwned(true)
        try await eventually { store.isPro }
        #expect(store.isPro)
    }

    @Test("A purchase that does not verify is reported, and the message can be cleared")
    func failing() async {
        let purchases = FakePurchases()
        purchases.set(.fails)
        let store = makeStore(purchases)
        await store.start()

        await store.purchase()
        #expect(store.state == .failed)
        #expect(!store.isPro)

        store.dismissError()
        #expect(store.state == .idle)
    }

    // MARK: - Restoring

    @Test("Restoring finds a purchase made on another iPhone")
    func restoreFinds() async {
        let purchases = FakePurchases()
        purchases.setRestoreFinds(true)
        let store = makeStore(purchases)
        await store.start()
        #expect(!store.isPro)

        await store.restore()

        #expect(store.isPro)
        #expect(store.state == .idle)
    }

    /// Saying nothing here reads as the button being broken.
    @Test("Restoring with nothing to restore says so")
    func restoreFindsNothing() async {
        let store = makeStore()
        await store.start()

        await store.restore()

        #expect(!store.isPro)
        #expect(store.state == .nothingToRestore)
    }

    @Test("Backing out of the restore sign-in is not a failure")
    func restoreCancelled() async {
        let purchases = FakePurchases()
        purchases.setRestoreCancels(true)
        let store = makeStore(purchases)
        await store.start()

        await store.restore()

        #expect(store.state == .idle)
    }

    // MARK: - Ownership changing elsewhere

    @Test("A refund takes Pro away without the app being reopened")
    func refund() async throws {
        let purchases = FakePurchases(owned: true)
        let store = makeStore(purchases)
        await store.start()
        #expect(store.isPro)

        purchases.setOwned(false)
        try await eventually { !store.isPro }

        #expect(!store.isPro)
        #expect(!store.isUnlocked(.carPlayLibrary))
    }

    /// The car can connect before anything has asked the App Store. What was
    /// true last launch is the starting point, and the truth replaces it.
    @Test("An owner is an owner from the first line of the next launch")
    func ownershipIsRememberedUntilAsked() async {
        let defaults = freshDefaults()
        let owner = makeStore(FakePurchases(owned: true), defaults: defaults)
        await owner.start()
        #expect(owner.isPro)

        // Before `start()`: nothing has been asked yet.
        let relaunched = makeStore(FakePurchases(owned: true), defaults: defaults)
        #expect(relaunched.isPro)

        // And a remembered answer that is no longer true does not survive
        // being checked.
        let refunded = makeStore(FakePurchases(owned: false), defaults: defaults)
        #expect(refunded.isPro)
        await refunded.start()
        #expect(!refunded.isPro)
    }

    // MARK: - The price

    @Test("The price comes from the App Store, and is asked for again if it could not be fetched")
    func productLoading() async {
        let purchases = FakePurchases()
        purchases.setProductAvailable(false)
        let store = makeStore(purchases)
        await store.start()

        #expect(store.product == nil)
        #expect(store.productUnavailable)

        purchases.setProductAvailable(true)
        await store.loadProduct()

        #expect(store.product?.id == ProProduct.proID)
        #expect(store.product?.displayPrice.isEmpty == false)
        #expect(!store.productUnavailable)
    }

    // MARK: - Automatic downloads

    /// The switch can be left on by a listener whose Pro was later refunded.
    /// Three places ask this question and all three must hear the same answer.
    @Test("New episodes download by themselves only with the switch on and Pro to honour it")
    func automaticDownloadsNeedBoth() async {
        let defaults = freshDefaults()
        let free = makeStore(FakePurchases(owned: false), defaults: defaults)
        await free.start()
        let owner = makeStore(FakePurchases(owned: true), defaults: freshDefaults())
        await owner.start()

        let switchOn = freshDefaults()
        switchOn.set(true, forKey: PreferenceKey.autoDownloadsNewEpisodes)
        let switchOff = freshDefaults()

        #expect(!free.downloadsNewEpisodes(defaults: switchOn))
        #expect(!free.downloadsNewEpisodes(defaults: switchOff))
        #expect(owner.downloadsNewEpisodes(defaults: switchOn))
        #expect(!owner.downloadsNewEpisodes(defaults: switchOff))
    }

    // MARK: -

    /// Waits for something that arrives on another task, but not for ever.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// No purchase without a price (pre-submission hardening AR10).
@Suite("Unlock Pro waits for its price")
@MainActor
struct PurchaseNeedsAPriceTests {

    private func store(_ purchases: FakePurchases) -> ProStore {
        ProStore(purchases: purchases, defaults: TestDefaults.named("quietcast.tests.pro.\(UUID().uuidString)"))
    }

    @Test("With no price from the App Store the button is off, and pressing it buys nothing")
    func noPriceNoPurchase() async {
        let purchases = FakePurchases()
        purchases.setProductAvailable(false)
        let pro = store(purchases)
        await pro.loadProduct()

        #expect(pro.product == nil)
        #expect(!pro.canPurchase)
        await pro.purchase()
        #expect(!pro.isPro, "a purchase went ahead at a price the app never showed")
        #expect(await !purchases.ownsPro())
    }

    @Test("Once the price is known the button is on")
    func priceKnownCanPurchase() async {
        let pro = store(FakePurchases())
        await pro.loadProduct()
        #expect(pro.product?.displayPrice == "£9.99")
        #expect(pro.canPurchase)
    }
}

/// What the paywall says, decided once for both apps. Was in iOS's
/// `ProContent`.
@Suite("What the paywall says")
@MainActor
struct PaywallWordingTests {

    private func store(_ purchases: FakePurchases = FakePurchases()) -> ProStore {
        ProStore(purchases: purchases, defaults: TestDefaults.named("quietcast.tests.pro.\(UUID().uuidString)"))
    }

    @Test("What the listener reached for leads the list, and nothing is lost")
    func reasonLeads() {
        #expect(ProStore.features(leading: nil) == ProFeature.allCases)
        #expect(ProStore.features(leading: .carPlayLibrary) == [.carPlayLibrary, .downloads, .automaticDownloads])
        #expect(Set(ProStore.features(leading: .automaticDownloads)) == Set(ProFeature.allCases))
    }

    /// Reached from Settings, the paywall does not open on a reproach.
    @Test("Spent free downloads are mentioned only when a refused download raised the paywall")
    func allowanceSpent() async {
        let pro = store()
        await pro.start()
        #expect(!pro.saysAllowanceSpent(reaching: .downloads), "said with downloads still left")
        for _ in 1...3 { pro.recordFreeDownload() }
        #expect(pro.saysAllowanceSpent(reaching: .downloads))
        #expect(!pro.saysAllowanceSpent(reaching: nil))
        #expect(!pro.saysAllowanceSpent(reaching: .carPlayLibrary))
    }

    @Test("An owner is never told their free downloads are spent")
    func ownerNotTold() async {
        let pro = store(FakePurchases(owned: true))
        for _ in 1...3 { pro.recordFreeDownload() }
        await pro.start()
        #expect(!pro.saysAllowanceSpent(reaching: .downloads))
    }

    @Test("Each outcome has its notice, and a quiet store has none")
    func notices() async {
        let purchases = FakePurchases()
        let pro = store(purchases)
        await pro.start()
        #expect(pro.notice == nil)

        purchases.set(.fails)
        await pro.purchase()
        #expect(pro.notice == .failed)
        pro.dismissError()
        #expect(pro.notice == nil)

        purchases.set(.pending)
        await pro.purchase()
        #expect(pro.notice == .pending)

        let restoring = store()
        await restoring.start()
        await restoring.restore()
        #expect(restoring.notice == .nothingToRestore)
    }

    @Test("No price and no store: says the store can't be reached")
    func unreachable() async {
        let purchases = FakePurchases()
        purchases.setProductAvailable(false)
        let pro = store(purchases)
        await pro.start()
        #expect(pro.notice == .storeUnreachable)

        purchases.setProductAvailable(true)
        await pro.loadProduct()
        #expect(pro.notice == nil, "still unreachable once the price arrived")
    }
}

/// When Pro is mentioned unasked (1.1): once after the first server
/// connects, and the allowance as a download starts.
@Suite("Pro, said at the right moments")
@MainActor
struct ProIntroductionTests {

    private func store(_ purchases: FakePurchases = FakePurchases()) -> ProStore {
        ProStore(purchases: purchases, defaults: TestDefaults.named("quietcast.tests.pro.\(UUID().uuidString)"))
    }

    @Test("Offered once after a server connects, and never again, whatever the answer")
    func offeredOnce() async {
        let pro = store()
        #expect(await pro.shouldIntroduce(hasServer: true))
        pro.markIntroduced()
        #expect(await !pro.shouldIntroduce(hasServer: true), "offered a second time")
    }

    @Test("Not before a server is connected: a price before the app has shown it works")
    func notWithoutAServer() async {
        #expect(await !store().shouldIntroduce(hasServer: false))
    }

    /// The cached answer says free on a reinstall; the App Store knows better.
    @Test("Never to an owner, asking the App Store rather than last launch's answer")
    func neverToAnOwner() async {
        let pro = store(FakePurchases(owned: true))
        #expect(!pro.isPro, "the test needs the stale answer to start from")
        #expect(await !pro.shouldIntroduce(hasServer: true))
    }

    @Test("The allowance is mentioned to a free listener, counted after the download, and never to an owner")
    func allowanceToMention() async {
        let free = store()
        await free.start()
        #expect(free.freeDownloadsToMention == 3)
        free.recordFreeDownload()
        #expect(free.freeDownloadsToMention == 2)
        free.recordFreeDownload()
        free.recordFreeDownload()
        #expect(free.freeDownloadsToMention == 0)

        let owner = store(FakePurchases(owned: true))
        await owner.start()
        #expect(owner.freeDownloadsToMention == nil)
    }
}
