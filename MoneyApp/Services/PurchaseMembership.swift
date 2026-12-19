import Foundation

/// Existing product identifiers are unchanged. Family identifiers are proposed
/// for the isolated Xcode test fixture; confirm them in App Store Connect
/// before enabling the Family catalog. No pricing or production setup here.
enum PurchaseProductRegistry {
    static let yearly = "com.dantopspin.moneyapp.pro.yearly"
    static let monthly = "com.dantopspin.moneyapp.pro.monthly"
    static let welcome = "pro.annual.welcome"
    static let lifetime = "pro.lifetime"
    static let familyYearly = "com.dantopspin.moneyapp.family.yearly"
    static let familyMonthly = "com.dantopspin.moneyapp.family.monthly"

    static let proIDs = [yearly, monthly, welcome, lifetime]
    static let familyIDs = [familyYearly, familyMonthly]
    static let entitlementIDs = proIDs + familyIDs

    enum Tier: Equatable, Sendable { case pro, family }
    static func tier(for id: String) -> Tier? {
        if familyIDs.contains(id) { return .family }
        if proIDs.contains(id) { return .pro }
        return nil
    }
}

/// In-memory verified StoreKit evidence. No boolean persisted across Apple
/// accounts, no CloudKit participant ID, no grants from unverified transactions.
/// StoreKit supplies its own locally available signed entitlements.
struct PurchaseMembership: Equatable, Sendable {
    enum Resolution: Equatable, Sendable { case unresolved, entitled, notEntitled }
    enum Ownership: Equatable, Hashable, Sendable { case purchased, familyShared }
    enum BillingSource: Equatable, Sendable {
        case unresolved, none, purchased, sharedViaAppleFamily, purchasedAndShared
    }
    struct TransactionKey: Hashable, Sendable {
        let id: UInt64
        let ownership: Ownership
    }
    struct Chain: Hashable, Sendable {
        let originalID: UInt64
        let ownership: Ownership
    }

    /// One observed version of a verified transaction, including inactive
    /// versions which must supersede earlier active evidence for this chain.
    struct Evidence: Equatable, Sendable {
        let transactionID: UInt64
        let originalID: UInt64
        let productID: String
        let ownership: Ownership
        let purchasedAt: Date
        let signedAt: Date
        let subscriptionGroupID: String?
        let allowed: Bool
        let accessEnd: Date?

        var key: TransactionKey { TransactionKey(id: transactionID, ownership: ownership) }
        var chain: Chain { Chain(originalID: originalID, ownership: ownership) }

        func active(at now: Date) -> Bool {
            guard allowed, PurchaseProductRegistry.tier(for: productID) != nil else { return false }
            if productID == PurchaseProductRegistry.lifetime { return accessEnd == nil }
            return accessEnd.map { $0 > now } ?? false
        }
    }

    private(set) var resolved = false
    private(set) var uncertain = false
    private(set) var active: [Evidence] = []

    /// Resolve latest per subscription chain AND ownership. A direct purchase
    /// and inherited purchase can coexist even in the same subscription group.
    static func resolving(_ observations: [Evidence], uncertain: Bool = false,
                          denied: [TransactionKey: Date] = [:], deniedChains: [Chain: Date] = [:], now: Date) -> Self {
        var latest: [Chain: Evidence] = [:]
        for evidence in observations where PurchaseProductRegistry.tier(for: evidence.productID) != nil {
            if let prior = latest[evidence.chain] {
                if evidence.purchasedAt < prior.purchasedAt { continue }
                if evidence.purchasedAt == prior.purchasedAt && evidence.signedAt < prior.signedAt { continue }
                if evidence.purchasedAt == prior.purchasedAt && evidence.signedAt == prior.signedAt {
                    if evidence.transactionID < prior.transactionID { continue }
                    // For two versions of one transaction, a denied status
                    // wins rather than allowing iteration order to unlock it.
                    if evidence.transactionID == prior.transactionID && !prior.allowed && evidence.allowed { continue }
                }
            }
            latest[evidence.chain] = evidence
        }
        let records = latest.values.filter { evidence in
            evidence.active(at: now) && denied[evidence.key] == nil &&
            (deniedChains[evidence.chain].map { evidence.purchasedAt > $0 } ?? true)
        }
        var result = Self()
        result.resolved = true
        result.uncertain = uncertain
        result.active = records.sorted {
            if $0.transactionID != $1.transactionID { return $0.transactionID < $1.transactionID }
            return $0.ownership == .purchased && $1.ownership != .purchased
        }
        return result
    }

    mutating func invalidate(transaction: TransactionKey, chain: Chain, purchasedAt: Date, now: Date) {
        active.removeAll {
            !$0.active(at: now) || $0.key == transaction ||
            ($0.chain == chain && $0.purchasedAt <= purchasedAt)
        }
    }

    mutating func expire(at now: Date) { active.removeAll { !$0.active(at: now) } }

    var pro: Resolution { resolution(for: !active.isEmpty) }
    var family: Resolution { resolution(for: active.contains { PurchaseProductRegistry.familyIDs.contains($0.productID) }) }
    var isLifetime: Bool { active.contains { $0.productID == PurchaseProductRegistry.lifetime } }
    var hasSubscription: Bool { active.contains { $0.productID != PurchaseProductRegistry.lifetime } }
    var hasPurchasedSubscription: Bool {
        active.contains { $0.productID != PurchaseProductRegistry.lifetime && $0.ownership == .purchased }
    }
    var purchasedSubscriptionGroups: Set<String> {
        Set(active.filter { $0.productID != PurchaseProductRegistry.lifetime && $0.ownership == .purchased }
            .compactMap(\.subscriptionGroupID))
    }
    var purchasedFamilySubscriptionGroups: Set<String> {
        Set(active.filter { PurchaseProductRegistry.familyIDs.contains($0.productID) && $0.ownership == .purchased }
            .compactMap(\.subscriptionGroupID))
    }
    var familyOwnerships: Set<Ownership> {
        Set(active.filter { PurchaseProductRegistry.familyIDs.contains($0.productID) }.map(\.ownership))
    }
    var familyBillingSource: BillingSource {
        let ownerships = familyOwnerships
        if ownerships.contains(.purchased) { return ownerships.contains(.familyShared) ? .purchasedAndShared : .purchased }
        if ownerships.contains(.familyShared) { return .sharedViaAppleFamily }
        return family == .unresolved ? .unresolved : .none
    }
    var nextExpiry: Date? { active.compactMap(\.accessEnd).min() }

    private func resolution(for active: Bool) -> Resolution {
        if active { return .entitled }
        return !resolved || uncertain ? .unresolved : .notEntitled
    }
}
