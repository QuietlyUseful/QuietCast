import Foundation
import StoreKit
import StoreKitTest
import Testing
@testable import QuietCastCore

/// Finds the test bundle, which is where `QuietCast.storekit` is copied.
private final class TestBundleMarker {}

/// `StoreKitPurchases` and `ProStore` against a StoreKit test session loaded
/// from the same `QuietCast.storekit` the scheme runs with.
///
/// Everything in `ProStoreTests` runs against a fake App Store. This is the
/// check that the real one behaves the way the fake says it does: that the
/// product exists under the identifier the code asks for, that buying it
/// grants the entitlement the code looks for, and that a refund takes it away
/// again.
///
/// **The app hosting these tests makes no StoreKit call of its own**
/// (`QuietCastApp.isHostingUnitTests`). It must not: the first call a process
/// makes decides which App Store it talks to, so one made before the session
/// below exists sends every later one to Apple's sandbox, where this product
/// is not found and a restore puts a sign-in sheet on the screen and waits.
@MainActor
@Suite("StoreKit, against a test session", .serialized, .timeLimit(.minutes(1)))
final class StoreKitPurchaseTests {

    private let session: SKTestSession

    init() throws {
        let url = try #require(
            Bundle(for: TestBundleMarker.self).url(forResource: "QuietCast", withExtension: "storekit"),
            "QuietCast.storekit is not in the test bundle"
        )
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    /// Nothing bought in a test is left behind for the next run of the app on
    /// this simulator to find.
    deinit {
        session.clearTransactions()
    }

    private func freshDefaults() -> any KeyValueStore {
        TestDefaults.named("quietcast.tests.storekit.\(UUID().uuidString)")
    }

    private func makeStore(_ defaults: any KeyValueStore? = nil) -> ProStore {
        ProStore(purchases: StoreKitPurchases(), defaults: defaults ?? freshDefaults())
    }

    /// Waits for something that arrives on StoreKit's own schedule, but not
    /// for ever.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test("The product exists under the identifier the code asks for, with a price")
    func productLoads() async throws {
        let product = try await StoreKitPurchases().product()
        #expect(product.id == StoreKitPurchases.proProductID)
        #expect(product.displayPrice.contains("9.99"))
    }

    @Test("Nobody owns Pro before buying it")
    func startsFree() async {
        let store = makeStore()
        await store.start()
        #expect(!store.isPro)
        #expect(store.product != nil)
        #expect(!store.productUnavailable)
    }

    @Test("Buying unlocks Pro, and it is still unlocked at the next launch")
    func buying() async throws {
        let defaults = freshDefaults()
        let store = makeStore(defaults)
        await store.start()
        await store.purchase()
        #expect(store.isPro)
        #expect(store.state == .idle)
        #expect(session.allTransactions().count == 1)
        for feature in ProFeature.allCases {
            #expect(store.isUnlocked(feature))
        }

        let relaunched = makeStore(defaults)
        #expect(relaunched.isPro)
        await relaunched.start()
        #expect(relaunched.isPro)
    }

    /// A purchase made through a store of its own, as another device would.
    /// The price is loaded first, as the paywall does before its button can
    /// be pressed: since pre-submission hardening AR10, `purchase()` refuses
    /// without a product, and these two tests, which bought on a store
    /// nobody had started, stopped buying anything.
    private func buyOnAnotherStore() async {
        let elsewhere = makeStore()
        await elsewhere.loadProduct()
        await elsewhere.purchase()
    }

    @Test("A purchase made elsewhere is found on a device that has never seen it")
    func ownedOnAnotherDevice() async throws {
        await buyOnAnotherStore()

        let other = makeStore()
        #expect(!other.isPro)
        await other.start()
        #expect(other.isPro)
    }

    @Test("A refund takes Pro away, without the app being reopened")
    func refund() async throws {
        let store = makeStore()
        await store.start()
        await store.purchase()
        #expect(store.isPro)

        let transaction = try #require(session.allTransactions().first)
        try session.refundTransaction(identifier: transaction.identifier)
        try await eventually { !store.isPro }
        #expect(!store.isPro)
        #expect(!store.isUnlocked(.carPlayLibrary))
        #expect(!store.admitsDownload(from: .automatic))
    }

    private let offline = StoreKitError.networkError(URLError(.notConnectedToInternet))

    @Test("A purchase that cannot reach the App Store is reported, charges nothing and can be tried again")
    func failedPurchase() async throws {
        let store = makeStore()
        await store.start()
        try await session.setSimulatedError(.generic(offline), forAPI: .purchase)
        await store.purchase()

        #expect(!store.isPro)
        #expect(store.state == .failed)
        #expect(session.allTransactions().isEmpty)

        try await session.setSimulatedError(nil, forAPI: .purchase)
        await store.purchase()
        #expect(store.isPro)
        #expect(store.state == .idle)
    }

    @Test("Restoring after buying finds the purchase")
    func restoreFindsPurchase() async {
        await buyOnAnotherStore()
        let store = makeStore()
        await store.restore()
        #expect(store.isPro)
        #expect(store.state == .idle)
    }

    @Test("A restore that cannot reach the App Store is reported")
    func restoreFails() async throws {
        let store = makeStore()
        await store.start()
        try await session.setSimulatedError(.generic(offline), forAPI: .appStoreSync)
        await store.restore()
        #expect(!store.isPro)
        #expect(store.state == .failed)
        try await session.setSimulatedError(nil, forAPI: .appStoreSync)
    }

    /// The paywall shows the price it is given and says so when there is
    /// none; it must be able to get one later without a relaunch.
    @Test("With no connection there is no price, and the price arrives once there is one")
    func priceArrivesLater() async throws {
        try await session.setSimulatedError(.generic(offline), forAPI: .loadProducts)
        let store = makeStore()
        await store.start()
        #expect(store.product == nil)
        #expect(store.productUnavailable)
        #expect(!store.isPro)

        try await session.setSimulatedError(nil, forAPI: .loadProducts)
        await store.loadProduct()
        #expect(store.product?.displayPrice.contains("9.99") == true)
        #expect(!store.productUnavailable)
    }

    @Test("A purchase waiting for approval is pending, and unlocks when it is approved")
    func askToBuy() async throws {
        session.askToBuyEnabled = true

        let store = makeStore()
        await store.start()
        await store.purchase()
        #expect(store.state == .pending)
        #expect(!store.isPro)

        let transaction = try #require(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: transaction.identifier)
        try await eventually { store.isPro }
        #expect(store.isPro)
    }

    @Test("Restoring with nothing bought says there is nothing to restore")
    func restoreFindsNothing() async {
        let store = makeStore()
        await store.start()
        await store.restore()
        #expect(!store.isPro)
        #expect(store.state == .nothingToRestore)
    }
}
