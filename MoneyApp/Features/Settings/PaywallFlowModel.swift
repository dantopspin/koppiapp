import Foundation
import Observation
import StoreKit

/// Commerce state extracted from ProPlansView. The host supplies its own UI
/// and StoreKit purchase action. No presentation or styling dependencies.
@MainActor @Observable
final class PaywallFlowModel {
    enum Operation { case purchase, restore }
    let purchases: PurchaseManager
    private let defaults: UserDefaults
    private(set) var selectedID = PurchaseManager.yearlyID
    private(set) var welcome = false
    private(set) var operation: Operation?
    var message: LocalizedStringResource?
    private(set) var didClose = false
    var busy: Bool { operation != nil || purchases.isCommerceBusy }
    var hasSeenExitOffer: Bool { defaults.bool(forKey: "hasSeenExitOffer") }

    init(purchases: PurchaseManager, defaults: UserDefaults = .standard) {
        self.purchases = purchases
        self.defaults = defaults
    }

    var effectiveSelectedID: String {
        PurchaseManager.preferredRegularProductID(selected: selectedID, available: purchases.availableRegularProductIDs) ?? selectedID
    }

    func selected(offer: Bool) -> Product? {
        purchases.product(id: offer ? PurchaseManager.welcomeID : effectiveSelectedID)
    }

    var annualOfferAvailable: Bool {
        guard !hasSeenExitOffer, purchases.entitlement == .notEntitled,
              let annual = purchases.product(id: PurchaseManager.yearlyID),
              let deal = purchases.product(id: PurchaseManager.welcomeID),
              let group = annual.subscription?.subscriptionGroupID,
              deal.subscription?.subscriptionGroupID == group,
              deal.priceFormatStyle.currencyCode == annual.priceFormatStyle.currencyCode
        else { return false }
        return deal.price < annual.price
    }

    func prepare() async {
        purchases.prepareCatalog()
        if purchases.entitlement == .unresolved { await purchases.refreshEntitlements() }
        guard !Task.isCancelled else { return }
        reconcileCatalog()
        reconcileEntitlement()
    }

    func reconcileCatalog() {
        if let valid = PurchaseManager.preferredRegularProductID(selected: selectedID, available: purchases.availableRegularProductIDs) {
            selectedID = valid
        }
    }

    func reconcileEntitlement() {
        if purchases.isPro && !busy && message == nil { close() }
    }

    func selectPlan(_ id: String) {
        guard !busy, !didClose, purchases.availableRegularProductIDs.contains(id) else { return }
        selectedID = id
    }

    func openAnnualOffer() {
        guard annualOfferAvailable, !busy, !didClose else { return }
        defaults.set(true, forKey: "hasSeenExitOffer")
        welcome = true
    }

    func dismissAnnualOffer() { welcome = false }

    func actionTitle(_ product: Product) -> LocalizedStringResource {
        if operation == .restore { return "Restoring purchases…" }
        if busy { return "Purchasing…" }
        if purchases.entitlement == .unresolved { return "Checking membership…" }
        return ctaTitle(product)
    }

    func ctaTitle(_ product: Product) -> LocalizedStringResource {
        product.id == PurchaseManager.lifetimeID
            ? "Unlock Lifetime · \(product.displayPrice)"
            : "Get Koppi Pro · \(product.displayPrice)"
    }

    func title(id: String) -> LocalizedStringResource {
        switch id {
        case PurchaseManager.lifetimeID: "Lifetime"
        case PurchaseManager.monthlyID: "Monthly"
        default: "Annual"
        }
    }

    func billed(_ product: Product) -> LocalizedStringResource {
        switch product.id {
        case PurchaseManager.lifetimeID: "\(product.displayPrice)"
        case PurchaseManager.monthlyID: "\(product.displayPrice) per month"
        default: "\(product.displayPrice) per year"
        }
    }

    func badge(_ product: Product) -> LocalizedStringResource? {
        if product.id == PurchaseManager.lifetimeID { return "Pay once" }
        let reference: Decimal?
        if product.id == PurchaseManager.yearlyID {
            reference = purchases.monthly.flatMap {
                $0.priceFormatStyle.currencyCode == product.priceFormatStyle.currencyCode ? $0.price * 12 : nil
            }
        } else if product.id == PurchaseManager.welcomeID {
            reference = purchases.yearly.flatMap {
                $0.priceFormatStyle.currencyCode == product.priceFormatStyle.currencyCode ? $0.price : nil
            }
        } else { return nil }
        guard let reference, reference > product.price, reference > 0 else { return nil }
        let percent = NSDecimalNumber(decimal: (1 - product.price / reference) * 100).doubleValue
        return "Save \(Int(percent.rounded()))%"
    }

    func startPurchase(_ displayed: Product, purchase: @MainActor (Product) async throws -> Product.PurchaseResult) async {
        guard !busy, !didClose, purchases.entitlement == .notEntitled,
              let product = selected(offer: welcome), product.id == displayed.id,
              product.price == displayed.price,
              product.priceFormatStyle.currencyCode == displayed.priceFormatStyle.currencyCode,
              let token = purchases.beginCommerce() else { return }
        operation = .purchase
        defer {
            operation = nil
            purchases.endCommerce(token)
            reconcileEntitlement()
        }
        do {
            switch try await purchase(product) {
            case .success(let verification):
                if await purchases.handle(.success(verification)) { close() }
                else { message = "Purchase could not be verified." }
            case .pending: message = "Purchase is pending approval."
            case .userCancelled: break
            @unknown default: message = "Couldn't complete purchase. Please try again."
            }
        } catch { message = "Couldn't complete purchase. Please try again." }
    }

    func restore() async {
        guard !busy, !didClose, let token = purchases.beginCommerce() else { return }
        operation = .restore
        defer {
            operation = nil
            purchases.endCommerce(token)
            reconcileEntitlement()
        }
        do {
            try await purchases.restoreWithFeedback()
            if purchases.isPro { close() }
            else { message = "No active Pro purchase was found." }
        } catch { message = "Couldn't restore purchases. Please try again." }
    }

    func close() {
        guard !didClose else { return }
        didClose = true
        welcome = false
    }
}
