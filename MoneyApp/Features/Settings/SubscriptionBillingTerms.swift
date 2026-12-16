import Foundation
import StoreKit

/// Billing disclosures, independent of destination presentation.
@MainActor
enum SubscriptionBillingTerms {
    static func billingCaption(_ product: Product) -> LocalizedStringResource {
        switch product.id {
        case PurchaseManager.lifetimeID: "One-time purchase · No subscription"
        case PurchaseManager.monthlyID: "\(product.displayPrice)/month · Auto-renews until canceled"
        default: "\(product.displayPrice)/year · Auto-renews until canceled"
        }
    }
}
