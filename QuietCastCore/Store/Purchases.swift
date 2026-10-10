import Foundation
import StoreKit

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

/// StoreKit 2.
///
/// QuietCast has one non-consumable product and no server of its own, so the
/// App Store is the only record of who has paid. Ownership is asked for at
/// launch and whenever StoreKit says something changed, which is also what
/// makes a refund take effect. Nothing about a purchase is sent anywhere by
/// this app: the "Data Not Collected" answer is unchanged by it.
public struct StoreKitPurchases: PurchaseProviding {

    /// Must match the product created in App Store Connect and the one in
    /// `QuietCast.storekit`. A mismatch is not a build error: the paywall
    /// simply has no price and the purchase fails.
    public static let proProductID = "uk.co.quietlyuseful.quietcast.pro"

    public init() {}

    public func product() async throws -> ProProduct {
        guard let product = try await Product.products(for: [Self.proProductID]).first else {
            throw PurchaseError.productUnavailable
        }
        return ProProduct(
            id: product.id,
            displayPrice: product.displayPrice,
            isFamilyShareable: product.isFamilyShareable
        )
    }

    public func purchase() async throws -> PurchaseOutcome {
        guard let product = try await Product.products(for: [Self.proProductID]).first else {
            throw PurchaseError.productUnavailable
        }
        switch try await product.purchase() {
        case .success(let verification):
            guard case .verified(let transaction) = verification else { throw PurchaseError.unverified }
            await transaction.finish()
            return .purchased
        case .userCancelled:
            return .cancelled
        case .pending:
            return .pending
        @unknown default:
            return .cancelled
        }
    }

    public func restore() async throws {
        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            throw PurchaseError.cancelled
        }
    }

    public func ownsPro() async -> Bool {
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement else { continue }
            if transaction.productID == Self.proProductID && transaction.revocationDate == nil {
                return true
            }
        }
        return false
    }

    public func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                for await update in Transaction.updates {
                    if case .verified(let transaction) = update {
                        await transaction.finish()
                    }
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
