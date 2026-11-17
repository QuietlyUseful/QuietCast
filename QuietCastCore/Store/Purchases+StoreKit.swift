#if canImport(StoreKit)
import Foundation
import StoreKit

/// StoreKit 2.
///
/// QuietCast has one non-consumable product and no server of its own, so the
/// App Store is the only record of who has paid. Ownership is asked for at
/// launch and whenever StoreKit says something changed, which is also what
/// makes a refund take effect. Nothing about a purchase is sent anywhere by
/// this app: the "Data Not Collected" answer is unchanged by it.
public struct StoreKitPurchases: PurchaseProviding {

    public static let proProductID = ProProduct.proID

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
#endif
