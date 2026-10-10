#if DEBUG
import Foundation

/// A stand-in for the App Store, for UI tests and photographs.
///
/// A purchase made here always succeeds, at once, and lasts until the process
/// ends. Debug builds only: a release build has no way to reach it, and
/// `qc release` checks the built binary for its name.
///
/// Chosen with a launch argument, `-quietcastPro owned` or `-quietcastPro
/// free`, read in `AppServices`. Without the argument a debug build talks to
/// StoreKit like any other.
public final class PreviewPurchases: PurchaseProviding, @unchecked Sendable {

    private let lock = NSLock()
    private var owned: Bool

    public init(owned: Bool = false) {
        self.owned = owned
    }

    public func product() async throws -> ProProduct {
        ProProduct(id: StoreKitPurchases.proProductID, displayPrice: "£9.99", isFamilyShareable: true)
    }

    public func purchase() async throws -> PurchaseOutcome {
        lock.withLock { owned = true }
        return .purchased
    }

    public func restore() async throws {}

    public func ownsPro() async -> Bool {
        lock.withLock { owned }
    }

    public func changes() -> AsyncStream<Void> {
        AsyncStream { _ in }
    }
}
#endif
