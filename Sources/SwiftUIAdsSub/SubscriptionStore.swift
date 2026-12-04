import Combine
import StoreKit

@MainActor
public final class SubscriptionStore: ObservableObject {
    public enum PurchaseOutcome { case purchased, pending, cancelled }
    public enum PurchaseError: Error { case unknownProduct, unsupportedResult }

    @Published public private(set) var activeProductIDs: Set<String> = []
    private let productIDs: Set<String>
    private var updates: Task<Void, Never>?
    private var refreshGeneration = 0

    public var hasActiveSubscription: Bool { !activeProductIDs.isEmpty }

    public init(productIDs: [String]) {
        self.productIDs = Set(productIDs)
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                guard case .verified(let transaction) = result,
                      self.productIDs.contains(transaction.productID) else { continue }
                await self.refreshEntitlements()
                await transaction.finish()
            }
        }
    }

    deinit { updates?.cancel() }

    public func products(for ids: [String]? = nil) async throws -> [Product] {
        try await Product.products(for: (ids ?? Array(productIDs)).filter { productIDs.contains($0) })
    }

    public func refreshEntitlements() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        var active: Set<String> = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  productIDs.contains(transaction.productID),
                  transaction.revocationDate == nil,
                  !transaction.isUpgraded else { continue }
            active.insert(transaction.productID)
        }
        if generation == refreshGeneration { activeProductIDs = active }
    }

    public func purchase(_ product: Product) async throws -> PurchaseOutcome {
        guard productIDs.contains(product.id) else { throw PurchaseError.unknownProduct }
        switch try await product.purchase() {
        case .success(let result):
            let transaction = try result.payloadValue
            await refreshEntitlements()
            await transaction.finish()
            return .purchased
        case .pending: return .pending
        case .userCancelled: return .cancelled
        @unknown default: throw PurchaseError.unsupportedResult
        }
    }

    public func restorePurchases() async throws {
        try await AppStore.sync()
        await refreshEntitlements()
    }
}
