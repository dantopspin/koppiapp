import Foundation
import Observation
import OSLog
import StoreKit

/// StoreKit 2 subscriptions and lifetime access. Prices come from
/// the App Store (or `Products.storekit` when running from Xcode), never hard-coded.
@MainActor
@Observable
final class PurchaseManager {
    /// Must match the product IDs in App Store Connect and `Products.storekit`.
    static let yearlyID = PurchaseProductRegistry.yearly
    static let monthlyID = PurchaseProductRegistry.monthly
    static let welcomeID = PurchaseProductRegistry.welcome
    static let lifetimeID = PurchaseProductRegistry.lifetime
    static let familyYearlyID = PurchaseProductRegistry.familyYearly
    static let familyMonthlyID = PurchaseProductRegistry.familyMonthly
    static let familyProductIDs = PurchaseProductRegistry.familyIDs
    // Existing regular paywall still loads and displays only Pro products.
    static let productIDs = PurchaseProductRegistry.proIDs
    static let regularProductIDs = [yearlyID, monthlyID, lifetimeID]

    /// Keep a valid user selection; otherwise prefer annual, monthly, lifetime.
    /// The separate annual offer must never become the default regular package.
    static func preferredRegularProductID(selected: String, available: [String]) -> String? {
        let candidates = regularProductIDs.filter { available.contains($0) }
        return candidates.contains(selected) ? selected : candidates.first
    }

    /// Creation only: expiry never prevents use or editing of existing cards.
    static func canCreateCard(existingCount: Int, isPro: Bool) -> Bool {
        isPro || existingCount < 2
    }

    enum LoadState: Equatable {
        case idle, loading, loaded, failed
    }

    /// Unresolved until StoreKit's first answer: neither access nor a paywall yet.
    typealias Entitlement = PurchaseMembership.Resolution

    private(set) var products: [Product] = []
    private(set) var loadState: LoadState = .idle
    private(set) var membership = PurchaseMembership()
    var entitlement: Entitlement { membership.pro }
    var familyEntitlement: Entitlement { membership.family }
    var isPro: Bool { entitlement == .entitled }
    var isFamily: Bool { familyEntitlement == .entitled }
    /// Exact verified evidence, checked at action time even if the expiry
    /// task hasn't run yet. No cold-start cache or cloud membership grant.
    var hasVerifiedFamilyAccessNow: Bool {
        membership.active.contains {
            PurchaseProductRegistry.familyIDs.contains($0.productID) && $0.active(at: .now)
        }
    }

    func familySessionPermission() -> @Sendable () async -> Bool {
        { [weak self] in await self?.hasVerifiedFamilyAccessNow ?? false }
    }
    var isLifetime: Bool { membership.isLifetime }
    var hasSubscription: Bool { membership.hasSubscription }
    var hasPurchasedSubscription: Bool { membership.hasPurchasedSubscription }
    var familyBillingSource: PurchaseMembership.BillingSource { membership.familyBillingSource }
    var familyOwnerships: Set<PurchaseMembership.Ownership> { membership.familyOwnerships }
    var purchasedSubscriptionGroups: Set<String> { membership.purchasedSubscriptionGroups }
    private(set) var isCommerceBusy = false
    @ObservationIgnored private var commerceToken: UUID?

    /// One StoreKit sheet/sync operation across all paywall and membership entry points.
    func beginCommerce() -> UUID? {
        guard commerceToken == nil else { return nil }
        let token = UUID()
        commerceToken = token
        isCommerceBusy = true
        return token
    }

    func endCommerce(_ token: UUID) {
        guard commerceToken == token else { return }
        commerceToken = nil
        isCommerceBusy = false
    }

    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var initialEntitlementTask: Task<Void, Never>?
    // Only in-process verified negative events; never a cross-account disk cache.
    @ObservationIgnored private var deniedTransactions: [PurchaseMembership.TransactionKey: Date] = [:]
    @ObservationIgnored private var deniedChains: [PurchaseMembership.Chain: Date] = [:]
    @ObservationIgnored private let includeFamilyProducts: Bool
    @ObservationIgnored private var refreshID = UUID()
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var storefrontTask: Task<Void, Never>?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var catalogDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var catalogRequest = UUID()
    @ObservationIgnored private var catalogLoadedAt: ContinuousClock.Instant?
    @ObservationIgnored private var catalogAttemptedAt: ContinuousClock.Instant?
    @ObservationIgnored private let fetchCatalog: @MainActor () async throws -> [Product]
    @ObservationIgnored private let catalogTimeout: Duration
    private static let catalogLogger = Logger(subsystem: "com.dantopspin.moneyapp", category: "StoreKitCatalog")
    private static let catalogLifetime: Duration = .seconds(900)
    private static let automaticRetryDelay: Duration = .seconds(5)

    init(
        fetchCatalog: (@MainActor () async throws -> [Product])? = nil,
        catalogTimeout: Duration = .seconds(8),
        includeFamilyProducts: Bool = false,
        startBackgroundTasks: Bool = true
    ) {
        self.includeFamilyProducts = includeFamilyProducts
        let ids = includeFamilyProducts ? PurchaseProductRegistry.entitlementIDs : PurchaseProductRegistry.proIDs
        self.fetchCatalog = fetchCatalog ?? { try await Product.products(for: ids) }
        self.catalogTimeout = catalogTimeout
        guard startBackgroundTasks else { return }
        // Renewals, refunds, Ask to Buy approvals and purchases made on other devices.
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.process(result)
            }
        }
        initialEntitlementTask = Task { [weak self] in
            await self?.refreshEntitlements()
        }
        storefrontTask = Task { [weak self] in
            for await _ in Storefront.updates {
                guard let self else { return }
                self.invalidateCatalog()
                self.prepareCatalog(force: true)
            }
        }
    }

    var yearly: Product? { products.first { $0.id == Self.yearlyID } }
    var monthly: Product? { products.first { $0.id == Self.monthlyID } }

    func product(id: String) -> Product? {
        products.first { $0.id == id }
    }

    var availableRegularProductIDs: [String] {
        Self.regularProductIDs.filter { product(id: $0) != nil }
    }

    var availableFamilyProductIDs: [String] {
        guard includeFamilyProducts else { return [] }
        return Self.familyProductIDs.filter { product(id: $0) != nil }
    }

    func applyMembershipForTesting(_ next: PurchaseMembership) {
        membership = next
    }

    /// Compatibility entry point for integration tests and callers needing both
    /// answers. App startup and paywall presentation use prepareCatalog instead.
    func load() async {
        async let access: Void = refreshEntitlements()
        if let request = prepareCatalog(force: true) { await request.value }
        await access
    }

    /// Nonblocking, app-owned fetch. Opening/closing a paywall never cancels the
    /// shared request. A fresh complete catalog is reused; partial/failed results
    /// are retried on the next presentation or foreground, with a short cooldown.
    @discardableResult
    func prepareCatalog(force: Bool = false) -> Task<Void, Never>? {
        if let catalogTask { return catalogTask }
        let now = ContinuousClock.now
        let fresh = catalogLoadedAt.map { now - $0 < Self.catalogLifetime } ?? false
        if !force, fresh, availableRegularProductIDs.count == Self.regularProductIDs.count,
           !includeFamilyProducts || availableFamilyProductIDs.count == Self.familyProductIDs.count { return nil }
        if !force, let attempted = catalogAttemptedAt,
           now - attempted < Self.automaticRetryDelay { return nil }
        // Never use expired or old-storefront prices as a purchasable fallback.
        if !fresh { products = [] }
        catalogAttemptedAt = now
        let request = UUID()
        catalogRequest = request
        loadState = .loading
        let fetch = fetchCatalog
        let timeout = catalogTimeout
        let task = Task { [weak self] in
            do {
                let result = try await fetch()
                guard !Task.isCancelled else { return }
                self?.finishCatalog(request: request, result: result, started: now)
            } catch {
                self?.finishCatalog(request: request, result: nil, started: now)
            }
        }
        catalogTask = task
        catalogDeadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.catalogRequest == request else { return }
            // Cancel cooperatively, but release the visible state even if Apple's
            // request does not return promptly. Late completions cannot overwrite.
            self.catalogTask?.cancel()
            self.finishCatalog(request: request, result: nil, started: now)
        }
        return task
    }

    private func finishCatalog(request: UUID, result: [Product]?, started: ContinuousClock.Instant) {
        guard catalogRequest == request else { return }
        catalogRequest = UUID()
        catalogDeadlineTask?.cancel()
        catalogDeadlineTask = nil
        catalogTask = nil
        if let result {
            let catalogIDs = includeFamilyProducts ? PurchaseProductRegistry.entitlementIDs : Self.productIDs
            products = catalogIDs.compactMap { id in
                result.first { $0.id == id && Self.hasExpectedPackageTerms($0) }
            }
            catalogLoadedAt = .now
        }
        let count = availableRegularProductIDs.count
        loadState = count == 0 && availableFamilyProductIDs.isEmpty ? .failed : .loaded
        let elapsed = String(describing: ContinuousClock.now - started)
        Self.catalogLogger.info("Catalog finished: \(count, privacy: .public) regular products, \(elapsed, privacy: .public)")
    }

    // Do not advertise a monthly/yearly label for a misconfigured App Store product.
    private static func hasExpectedPackageTerms(_ product: Product) -> Bool {
        if product.id == lifetimeID { return product.type == .nonConsumable }
        if familyProductIDs.contains(product.id), !product.isFamilyShareable { return false }
        guard product.type == .autoRenewable,
              let period = product.subscription?.subscriptionPeriod, period.value == 1 else { return false }
        switch product.id {
        case monthlyID, familyMonthlyID: return period.unit == .month
        case yearlyID, welcomeID, familyYearlyID: return period.unit == .year
        default: return false
        }
    }

    private func invalidateCatalog() {
        catalogRequest = UUID()
        catalogTask?.cancel()
        catalogDeadlineTask?.cancel()
        catalogTask = nil
        catalogDeadlineTask = nil
        catalogLoadedAt = nil
        catalogAttemptedAt = nil
        products = []
        loadState = .idle
    }

    /// Handles the result of SwiftUI's `purchase` action. Returns true once Pro is unlocked.
    func handle(_ result: Product.PurchaseResult) async -> Bool {
        switch result {
        case .success(let verification):
            // A previously entitled user must not turn an unverified purchase
            // result into an apparent successful transaction.
            guard case .verified = verification else {
                await refreshEntitlements()
                return false
            }
            await process(verification)
            return isPro
        case .userCancelled, .pending:
            return false
        @unknown default:
            return false
        }
    }

    /// Keep existing verified access if sync fails; let the caller report the error.
    func restoreWithFeedback() async throws {
        try await AppStore.sync()
        await refreshEntitlements()
    }

    func restore() async {
        try? await restoreWithFeedback()
    }

    /// Shared policy for UI and execution boundaries. Never trusts cached UI state.
    static func allowsPro(productID: String, expirationDate: Date?, revocationDate: Date?, isUpgraded: Bool, now: Date = .now) -> Bool {
        guard PurchaseProductRegistry.entitlementIDs.contains(productID), revocationDate == nil, !isUpgraded else { return false }
        if productID == lifetimeID { return expirationDate == nil }
        return expirationDate.map { $0 > now } ?? false
    }

    /// A subscription's access once Apple's renewal state is known. Billing retry, expiry
    /// and revocation end access even if the transaction's date hasn't passed; the grace
    /// period continues it to `gracePeriodEnd`. Never grants more than `allowsPro` otherwise.
    static func allowsSubscription(state: Product.SubscriptionInfo.RenewalState?, productID: String, expirationDate: Date?,
                                   revocationDate: Date?, isUpgraded: Bool, gracePeriodEnd: Date?, now: Date = .now) -> Bool {
        let byDate = allowsPro(productID: productID, expirationDate: expirationDate, revocationDate: revocationDate,
                               isUpgraded: isUpgraded, now: now)
        switch state {
        case .inBillingRetryPeriod?, .expired?, .revoked?:
            return false
        case .inGracePeriod?:
            return byDate || allowsPro(productID: productID, expirationDate: gracePeriodEnd, revocationDate: revocationDate,
                                       isUpgraded: isUpgraded, now: now)
        default:
            return byDate
        }
    }

    private static func ownership(of transaction: Transaction) -> PurchaseMembership.Ownership? {
        switch transaction.ownershipType {
        case .purchased: return .purchased
        case .familyShared: return .familyShared
        default: return nil
        }
    }

    /// Convert only verified StoreKit values. Subscription status may reveal
    /// billing retry or grace; status for a different chain/ownership is not
    /// authority for this observation.
    private static func observation(of tx: Transaction,
                                    status: Product.SubscriptionInfo.Status? = nil,
                                    now: Date) -> PurchaseMembership.Evidence? {
        guard PurchaseProductRegistry.entitlementIDs.contains(tx.productID),
              let source = ownership(of: tx) else { return nil }
        let validType = tx.productID == lifetimeID ? tx.productType == .nonConsumable : tx.productType == .autoRenewable
        var graceEnd: Date?
        var renewalState: Product.SubscriptionInfo.RenewalState?
        if tx.productType == .autoRenewable, let status,
           case .verified(let latest) = status.transaction,
           latest.id == tx.id, latest.productID == tx.productID,
           latest.originalID == tx.originalID, latest.ownershipType == tx.ownershipType {
            renewalState = status.state
            if case .verified(let renewal) = status.renewalInfo { graceEnd = renewal.gracePeriodExpirationDate }
        }
        let allowed = validType && allowsSubscription(state: renewalState, productID: tx.productID,
            expirationDate: tx.expirationDate, revocationDate: tx.revocationDate,
            isUpgraded: tx.isUpgraded, gracePeriodEnd: graceEnd, now: now)
        let end = renewalState == .inGracePeriod ? [tx.expirationDate, graceEnd].compactMap { $0 }.max() : tx.expirationDate
        return PurchaseMembership.Evidence(transactionID: tx.id, originalID: tx.originalID,
            productID: tx.productID, ownership: source, purchasedAt: tx.purchaseDate, signedAt: tx.signedDate,
            subscriptionGroupID: tx.subscriptionGroupID, allowed: allowed, accessEnd: end)
    }

    private struct EntitlementScan {
        var observations: [PurchaseMembership.Evidence] = []
        var uncertain = false
    }

    /// No second purchase manager. Current signed StoreKit entitlements are
    /// authoritative; a group's verified status array can expose both a
    /// purchased and a family-shared subscription in the same group.
    private static func scanEntitlements(includeGroupStatuses: Bool = true) async -> EntitlementScan {
        var scan = EntitlementScan()
        var groups: Set<String> = []
        for await result in Transaction.currentEntitlements {
            guard !Task.isCancelled else { return scan }
            guard case .verified(let tx) = result else {
                // Verification failure is not a reason to offer a duplicate
                // purchase or treat an unverified transaction as access.
                scan.uncertain = true
                continue
            }
            guard PurchaseProductRegistry.entitlementIDs.contains(tx.productID) else { continue }
            var status: Product.SubscriptionInfo.Status?
            if tx.productType == .autoRenewable { status = await tx.subscriptionStatus }
            if let evidence = observation(of: tx, status: status, now: .now) {
                scan.observations.append(evidence)
            } else { scan.uncertain = true }
            if tx.productType == .autoRenewable, let group = tx.subscriptionGroupID { groups.insert(group) }
        }
        guard includeGroupStatuses else { return scan }
        for group in groups.sorted() {
            guard !Task.isCancelled else { return scan }
            // Group lookup can fail offline. Keep verified current-entitlement
            // evidence, but don't invent missing purchase provenance.
            guard let statuses = try? await Product.SubscriptionInfo.status(for: group) else { continue }
            for status in statuses {
                guard case .verified(let tx) = status.transaction else {
                    scan.uncertain = true
                    continue
                }
                guard tx.subscriptionGroupID == group,
                      PurchaseProductRegistry.entitlementIDs.contains(tx.productID) else { continue }
                if let evidence = observation(of: tx, status: status, now: .now) {
                    scan.observations.append(evidence)
                } else { scan.uncertain = true }
            }
        }
        return scan
    }

    static func hasActiveProEntitlement() async -> Bool {
        let scan = await scanEntitlements(includeGroupStatuses: false)
        guard !Task.isCancelled else { return false }
        return PurchaseMembership.resolving(scan.observations, uncertain: scan.uncertain, now: .now).pro == .entitled
    }

    static func hasActiveFamilyEntitlement() async -> Bool {
        let scan = await scanEntitlements()
        guard !Task.isCancelled else { return false }
        return PurchaseMembership.resolving(scan.observations, uncertain: scan.uncertain, now: .now).family == .entitled
    }

    /// Production callers use the default StoreKit lookup. The injected lookup
    /// permits deterministic boundary tests without changing global purchase state.
    static func requireActivePro(lookup: @MainActor () async -> Bool = { await hasActiveProEntitlement() }) async throws {
        guard await lookup() else { throw ProAccessError.subscriptionRequired }
    }

    /// This is a commerce gate only, not authorization to read or write a
    /// CKShare. Existing ledger recovery must not depend on paying again.
    static func requireActiveFamily(lookup: @MainActor () async -> Bool = { await hasActiveFamilyEntitlement() }) async throws {
        guard await lookup() else { throw FamilyPurchaseAccessError.subscriptionRequired }
    }

    /// Instance gate for interactive Family operations. Applies the same
    /// in-process revocation evidence as the UI; no boolean cache grant.
    func requireVerifiedFamilyAccess() async throws {
        await refreshEntitlements()
        guard !Task.isCancelled, membership.active.contains(where: {
            PurchaseProductRegistry.familyIDs.contains($0.productID) && $0.active(at: .now)
        }) else { throw FamilyPurchaseAccessError.subscriptionRequired }
    }

    func refreshEntitlements() async {
        let request = UUID()
        refreshID = request
        let scan = await Self.scanEntitlements()
        guard request == refreshID, !Task.isCancelled else { return }
        membership = PurchaseMembership.resolving(scan.observations, uncertain: scan.uncertain,
            denied: deniedTransactions, deniedChains: deniedChains, now: .now)
        scheduleExpiry()
        Reminders.clearLegacyTrialReminder()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let expiry = membership.nextExpiry else { return }
        // Earliest expiry matters even if another purchase still grants Pro:
        // purchased/shared ownership and Family capability may change first.
        expiryTask = Task { [weak self] in
            let delay = max(0, expiry.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.membership.expire(at: .now)
            self.expiryTask = nil
            await self.refreshEntitlements()
        }
    }

    /// The verified negative event immediately removes that transaction/chain
    /// BEFORE awaiting refresh. A stale in-flight sweep cannot regrant it.
    /// Preserve independent direct or inherited membership for other chains.
    private func process(_ result: VerificationResult<Transaction>) async {
        if case .verified(let tx) = result {
            if PurchaseProductRegistry.entitlementIDs.contains(tx.productID),
               let source = Self.ownership(of: tx) {
                let key = PurchaseMembership.TransactionKey(id: tx.id, ownership: source)
                let chain = PurchaseMembership.Chain(originalID: tx.originalID, ownership: source)
                // A newer verified transaction update may restore the exact
                // same transaction. Don't clear a newer revocation.
                if tx.revocationDate != nil || tx.isUpgraded {
                    refreshID = UUID()
                    deniedTransactions[key] = max(deniedTransactions[key] ?? tx.signedDate, tx.signedDate)
                    deniedChains[chain] = max(deniedChains[chain] ?? tx.purchaseDate, tx.purchaseDate)
                    membership.invalidate(transaction: key, chain: chain,
                                          purchasedAt: tx.purchaseDate, now: .now)
                    scheduleExpiry()
                } else if let denied = deniedTransactions[key], tx.signedDate > denied {
                    deniedTransactions.removeValue(forKey: key)
                    if let cutoff = deniedChains[chain], cutoff == tx.purchaseDate {
                        deniedChains.removeValue(forKey: chain)
                    }
                }
            }
            await tx.finish()
        }
        await refreshEntitlements()
    }

    func handleFamily(_ result: Product.PurchaseResult) async -> Bool {
        switch result {
        case .success(let verification):
            guard case .verified(let tx) = verification,
                  Self.familyProductIDs.contains(tx.productID) else {
                // Finish only verified transactions through the common
                // processing path; unknown products never unlock Family.
                await refreshEntitlements()
                return false
            }
            await process(verification)
            return hasVerifiedFamilyAccessNow
        case .pending, .userCancelled: return false
        @unknown default: return false
        }
    }

}


enum ProAccessError: LocalizedError {
    case subscriptionRequired

    var errorDescription: String? { String(localized: "Money Pro is required.") }
}


enum FamilyPurchaseAccessError: LocalizedError {
    case subscriptionRequired
    var errorDescription: String? { String(localized: "Koppi Family is required.", table: "FamilyCommerce") }
}
