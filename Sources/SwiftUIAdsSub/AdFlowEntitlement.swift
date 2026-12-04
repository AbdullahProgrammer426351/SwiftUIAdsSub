import Foundation
import Combine

@MainActor
final class AdFlowEntitlement: ObservableObject {
    static let shared = AdFlowEntitlement()

    @Published var hasActiveSubscription = false

    private init() {}
}
