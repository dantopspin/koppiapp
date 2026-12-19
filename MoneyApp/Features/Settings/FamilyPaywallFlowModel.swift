import Foundation
import Observation
import StoreKit

/// Adapter for the future dedicated Family plan presentation. The existing
/// Pro paywall, welcome offer and regular product selection remain untouched.
@MainActor @Observable
final class FamilyPaywallFlowModel {
    enum Feedback: Equatable { case pending, verificationFailed, failed, nothingToRestore }
    let purchases: PurchaseManager
    private(set) var selectedID = PurchaseManager.familyYearlyID
    private(set) var feedback: Feedback?
    var didUnlock: Bool { purchases.hasVerifiedFamilyAccessNow }
    var busy: Bool { purchases.isCommerceBusy }
    var selected: Product? {
        guard let id = preferredID else { return nil }
        return purchases.product(id: id)
    }
    private var preferredID: String? {
        let available = purchases.availableFamilyProductIDs
        return available.contains(selectedID) ? selectedID : available.first
    }
    var canPurchase: Bool {
        !busy && purchases.familyEntitlement == .notEntitled && selected != nil
    }

    init(purchases: PurchaseManager) { self.purchases = purchases }

    func prepare() async {
        purchases.prepareCatalog()
        if purchases.familyEntitlement == .unresolved { await purchases.refreshEntitlements() }
        if let id = preferredID { selectedID = id }
    }

    func select(_ id: String) {
        guard !busy, purchases.availableFamilyProductIDs.contains(id) else { return }
        selectedID = id
    }

    func purchase(_ displayed: Product, using action: @MainActor (Product) async throws -> Product.PurchaseResult) async {
        guard canPurchase, let product = selected, product.id == displayed.id,
              product.price == displayed.price,
              product.priceFormatStyle.currencyCode == displayed.priceFormatStyle.currencyCode,
              let token = purchases.beginCommerce() else { return }
        defer { purchases.endCommerce(token) }
        feedback = nil
        do {
            switch try await action(product) {
            case .success(let verification):
                guard case .verified(let tx) = verification, tx.productID == product.id else {
                    await purchases.refreshEntitlements()
                    feedback = .verificationFailed
                    return
                }
                if !(await purchases.handleFamily(.success(verification))) { feedback = .verificationFailed }
            case .pending: feedback = .pending
            case .userCancelled: break
            @unknown default: feedback = .failed
            }
        } catch { feedback = .failed }
    }

    func restore() async {
        guard let token = purchases.beginCommerce() else { return }
        defer { purchases.endCommerce(token) }
        feedback = nil
        do {
            try await purchases.restoreWithFeedback()
            if !didUnlock {
                feedback = purchases.familyEntitlement == .unresolved ? .verificationFailed : .nothingToRestore
            }
        } catch { feedback = .failed }
    }
}
