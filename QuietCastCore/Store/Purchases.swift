import Foundation

/// The one thing QuietCast sells.
public struct ProProduct: Sendable, Equatable {
    public let id: String
    /// The price in the buyer's own currency, as the App Store formats it.
    /// Never built here: a price typed into the app is wrong in every other
    /// storefront and wrong in this one the day it changes.
    public let displayPrice: String
    /// Whether one purchase covers the buyer's Family Sharing group. Switched
    /// on in App Store Connect, not here, and it cannot be switched off again
    /// once it is: so the paywall says it only when the App Store says so.
    public let isFamilyShareable: Bool

    public init(id: String, displayPrice: String, isFamilyShareable: Bool) {
        self.id = id
        self.displayPrice = displayPrice
        self.isFamilyShareable = isFamilyShareable
    }
}

public enum PurchaseOutcome: Sendable, Equatable {
    case purchased
    case cancelled
    /// Waiting on something outside the app: a parent's approval, a bank check.
    case pending
}

public enum PurchaseError: Error, Sendable, Equatable {
    /// The App Store did not return the product. Usually no connection.
    case productUnavailable
    /// The App Store's receipt for the purchase did not verify.
    case unverified
    /// The owner backed out of signing in. A decision, not a failure.
    case cancelled
}

/// The App Store, as far as the rest of the app needs to know about it.
///
/// A protocol so that everything which decides what is locked can be tested
/// without the App Store, a sandbox account or a network. The same shape as
/// the one in Drumwise, Quietly Useful's other app, on purpose: one way of
/// selling something once, understood once.
public protocol PurchaseProviding: Sendable {
    func product() async throws -> ProProduct
    func purchase() async throws -> PurchaseOutcome
    /// Asks the App Store to re-send what this Apple Account owns. Throws
    /// `PurchaseError.cancelled` if the owner backs out of signing in.
    func restore() async throws
    /// Whether this Apple Account owns Pro right now.
    func ownsPro() async -> Bool
    /// Fires whenever ownership may have changed outside a purchase made here:
    /// bought on another device, approved by a parent, refunded.
    func changes() -> AsyncStream<Void>
}

extension ProProduct {
    /// Must match the product created in App Store Connect and the one in
    /// `QuietCast.storekit` (and Play Console's, phase 3). A mismatch is not
    /// a build error: the paywall simply has no price and the purchase fails.
    public static let proID = "uk.co.quietlyuseful.quietcast.pro"
}
