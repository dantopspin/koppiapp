import Foundation
import StoreKit
import Testing
@testable import MoneyApp

@MainActor
struct PurchaseMembershipTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func evidence(_ product: String, id: UInt64 = 1, original: UInt64 = 1,
                          ownership: PurchaseMembership.Ownership = .purchased,
                          allowed: Bool = true, expiry: TimeInterval? = 3600,
                          purchaseOffset: TimeInterval = -100, signedOffset: TimeInterval = -10) -> PurchaseMembership.Evidence {
        PurchaseMembership.Evidence(transactionID: id, originalID: original, productID: product,
            ownership: ownership, purchasedAt: now.addingTimeInterval(purchaseOffset),
            signedAt: now.addingTimeInterval(signedOffset), subscriptionGroupID: "group",
            allowed: allowed, accessEnd: expiry.map { now.addingTimeInterval($0) })
    }

    @Test func coldLaunchAndVerificationFailureDoNotBecomeFalseEntitlement() {
        let initial = PurchaseMembership()
        #expect(initial.pro == .unresolved)
        #expect(initial.family == .unresolved)
        let uncertain = PurchaseMembership.resolving([], uncertain: true, now: now)
        #expect(uncertain.family == .unresolved)
        #expect(uncertain.active.isEmpty)
        let resolved = PurchaseMembership.resolving([], now: now)
        #expect(resolved.pro == .notEntitled)
        #expect(resolved.family == .notEntitled)
    }

    @Test func legacyProAndLifetimeDoNotGrantFamily() {
        let pro = evidence(PurchaseProductRegistry.yearly)
        let life = evidence(PurchaseProductRegistry.lifetime, id: 2, original: 2, expiry: nil)
        let state = PurchaseMembership.resolving([pro, life], now: now)
        #expect(state.pro == .entitled)
        #expect(state.isLifetime)
        #expect(state.family == .notEntitled)
        #expect(state.hasPurchasedSubscription)
    }

    @Test func directAndInheritedFamilyRemainIndependentEvenForMatchingIDs() {
        let direct = evidence(PurchaseProductRegistry.familyYearly, ownership: .purchased)
        let inherited = evidence(PurchaseProductRegistry.familyYearly, ownership: .familyShared)
        var state = PurchaseMembership.resolving([direct, inherited], now: now)
        #expect(state.family == .entitled)
        #expect(state.pro == .entitled)
        #expect(state.familyBillingSource == .purchasedAndShared)
        #expect(state.purchasedFamilySubscriptionGroups == Set(["group"]))
        state.invalidate(transaction: direct.key, chain: direct.chain, purchasedAt: direct.purchasedAt, now: now)
        #expect(state.family == .entitled)
        #expect(state.familyBillingSource == .sharedViaAppleFamily)
        #expect(state.purchasedFamilySubscriptionGroups.isEmpty)
        #expect(!state.hasPurchasedSubscription)
    }

    @Test func inheritedFamilyAndOwnProUseSeparateBillingProvenance() {
        let pro = evidence(PurchaseProductRegistry.monthly, id: 2, original: 2)
        let family = evidence(PurchaseProductRegistry.familyMonthly, ownership: .familyShared)
        let state = PurchaseMembership.resolving([pro, family], now: now)
        #expect(state.familyBillingSource == .sharedViaAppleFamily)
        #expect(state.purchasedFamilySubscriptionGroups.isEmpty)
        #expect(state.hasPurchasedSubscription)
        #expect(state.purchasedSubscriptionGroups == Set(["group"]))
    }

    @Test func revokedFamilyDoesNotRemoveDirectProOrRegrantFromStaleSweep() {
        let pro = evidence(PurchaseProductRegistry.monthly, id: 2, original: 2)
        let shared = evidence(PurchaseProductRegistry.familyMonthly, ownership: .familyShared)
        let state = PurchaseMembership.resolving([pro, shared], denied: [shared.key: now],
            deniedChains: [shared.chain: shared.purchasedAt], now: now)
        #expect(state.pro == .entitled)
        #expect(state.family == .notEntitled)
        #expect(state.active.count == 1)
    }

    @Test func upgradeAndNewRenewalSupersedeOldVersionsWithoutMixingOwnership() {
        let old = evidence(PurchaseProductRegistry.yearly, id: 1, original: 1, allowed: false)
        let upgrade = evidence(PurchaseProductRegistry.familyYearly, id: 2, original: 1, purchaseOffset: -5)
        let revokedOld = evidence(PurchaseProductRegistry.yearly, id: 1, original: 1, allowed: false, signedOffset: 10)
        let state = PurchaseMembership.resolving([upgrade, old, revokedOld],
            denied: [old.key: now], deniedChains: [old.chain: old.purchasedAt], now: now)
        #expect(state.family == .entitled)
        #expect(state.active.map(\.transactionID) == [2])
    }

    @Test func expiryOfOwnedFamilyLeavesInheritedProAndRemovesManagement() {
        let family = evidence(PurchaseProductRegistry.familyMonthly, expiry: 1)
        let pro = evidence(PurchaseProductRegistry.monthly, id: 2, original: 2, ownership: .familyShared)
        var state = PurchaseMembership.resolving([family, pro], now: now)
        #expect(state.nextExpiry == now.addingTimeInterval(1))
        state.expire(at: now.addingTimeInterval(2))
        #expect(state.family == .notEntitled)
        #expect(state.pro == .entitled)
        #expect(!state.hasPurchasedSubscription)
    }

    @Test func familyUsesExistingStoreKitExpiryRevocationAndGraceRules() {
        let id = PurchaseManager.familyMonthlyID
        let valid = now.addingTimeInterval(3600)
        #expect(PurchaseManager.allowsPro(productID: id, expirationDate: valid, revocationDate: nil, isUpgraded: false, now: now))
        #expect(!PurchaseManager.allowsPro(productID: id, expirationDate: valid, revocationDate: now, isUpgraded: false, now: now))
        #expect(!PurchaseManager.allowsPro(productID: id, expirationDate: valid, revocationDate: nil, isUpgraded: true, now: now))
        #expect(!PurchaseManager.allowsPro(productID: id, expirationDate: nil, revocationDate: nil, isUpgraded: false, now: now))
        #expect(PurchaseManager.allowsSubscription(state: .inGracePeriod, productID: id, expirationDate: now,
            revocationDate: nil, isUpgraded: false, gracePeriodEnd: valid, now: now))
        #expect(!PurchaseManager.allowsSubscription(state: .inBillingRetryPeriod, productID: id, expirationDate: valid,
            revocationDate: nil, isUpgraded: false, gracePeriodEnd: nil, now: now))
        #expect(!PurchaseManager.allowsPro(productID: "unknown.future.product", expirationDate: valid, revocationDate: nil, isUpgraded: false, now: now))
    }

    @Test func paidGateRequiresVerifiedAccessAndDoesNotRewriteLegacyProducts() async throws {
        await #expect(throws: FamilyPurchaseAccessError.self) {
            try await PurchaseManager.requireActiveFamily(lookup: { false })
        }
        try await PurchaseManager.requireActiveFamily(lookup: { true })
        #expect(PurchaseManager.regularProductIDs == [
            "com.dantopspin.moneyapp.pro.yearly", "com.dantopspin.moneyapp.pro.monthly", "pro.lifetime"
        ])
        #expect(Set(PurchaseManager.productIDs).isDisjoint(with: PurchaseManager.familyProductIDs))
    }
}
