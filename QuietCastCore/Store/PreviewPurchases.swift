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
        ProProduct(id: ProProduct.proID, displayPrice: "£9.99", isFamilyShareable: Self.isFamilyShareable)
    }

    /// What each platform's real store says, so a photograph promises no
    /// more than the shop does. The App Store product has Family Sharing; the
    /// Play product has no family library (play-console.md §5), and Play's
    /// listing pictures said "One purchase covers your family group" in
    /// every language until 23 Oct 2026.
    #if os(Android)
    static let isFamilyShareable = false
    #else
    static let isFamilyShareable = true
    #endif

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
