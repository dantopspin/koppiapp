import Foundation

/// One policy for all advertised Pro features. The UI is advisory; paid operations
/// independently verify StoreKit at their execution boundary.
enum ProFeature: CaseIterable {
    case receipt, applePayCapture, additionalCards

    @MainActor
    func allows(isPro: Bool, cardCount: Int = 0) -> Bool {
        switch self {
        case .receipt, .applePayCapture: isPro
        case .additionalCards: PurchaseManager.canCreateCard(existingCount: cardCount, isPro: isPro)
        }
    }
}
