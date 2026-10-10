import Foundation
@testable import QuietCastCore

/// The App Store, for a test: owns Pro or does not, and can be told to change
/// its mind or to fail.
///
/// Everything that decides what is locked is tested against this. That the
/// real StoreKit behaves the way this says it does is `StoreKitPurchaseTests`'
/// job, against a test session.
final class FakePurchases: PurchaseProviding, @unchecked Sendable {

    enum Behaviour: Equatable {
        case succeeds
        case cancelled
        case pending
        case fails
    }

    private let lock = NSLock()
    private var owned: Bool
    private var behaviour: Behaviour = .succeeds
    private var restoreFinds = false
    private var restoreCancels = false
    private var productIsAvailable = true
    private var continuations: [AsyncStream<Void>.Continuation] = []

    init(owned: Bool = false) {
        self.owned = owned
    }

    func set(_ behaviour: Behaviour) { lock.withLock { self.behaviour = behaviour } }
    func setProductAvailable(_ available: Bool) { lock.withLock { productIsAvailable = available } }
    /// What a restore will turn up: a purchase made on another device.
    func setRestoreFinds(_ finds: Bool) { lock.withLock { restoreFinds = finds } }
    func setRestoreCancels(_ cancels: Bool) { lock.withLock { restoreCancels = cancels } }

    /// Ownership changing outside the app: a refund, a parent's approval.
    func setOwned(_ owned: Bool) {
        let waiting = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            self.owned = owned
            return continuations
        }
        waiting.forEach { $0.yield() }
    }

    func product() async throws -> ProProduct {
        guard lock.withLock({ productIsAvailable }) else { throw PurchaseError.productUnavailable }
        return ProProduct(id: StoreKitPurchases.proProductID, displayPrice: "£9.99", isFamilyShareable: true)
    }

    func purchase() async throws -> PurchaseOutcome {
        switch lock.withLock({ behaviour }) {
        case .succeeds:
            lock.withLock { owned = true }
            return .purchased
        case .cancelled: return .cancelled
        case .pending: return .pending
        case .fails: throw PurchaseError.unverified
        }
    }

    func restore() async throws {
        if lock.withLock({ restoreCancels }) { throw PurchaseError.cancelled }
        lock.withLock { if restoreFinds { owned = true } }
    }

    func ownsPro() async -> Bool {
        lock.withLock { owned }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            lock.withLock { continuations.append(continuation) }
        }
    }
}

extension ProStore {
    /// A store for a test that is not about purchases: Pro is owned, so
    /// nothing is refused, and nothing is written to the test host's own
    /// defaults.
    @MainActor
    static func ownedForTesting() -> ProStore {
        let store = ProStore(
            purchases: FakePurchases(owned: true),
            defaults: UserDefaults(suiteName: "quietcast.tests.pro.\(UUID().uuidString)")!
        )
        store.assumeOwnedForTesting()
        return store
    }
}
