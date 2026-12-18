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
    static let yearlyID = "com.koppiapp.koppi.pro.yearly"
    static let monthlyID = "com.koppiapp.koppi.pro.monthly"
    static let welcomeID = "com.koppiapp.koppi.pro.annual.welcome"
    static let lifetimeID = "com.koppiapp.koppi.pro.lifetime"
    static let productIDs = [yearlyID, monthlyID, welcomeID, lifetimeID]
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
    enum Entitlement: Equatable {
        case unresolved, entitled, notEntitled
    }

    private(set) var products: [Product] = []
    private(set) var loadState: LoadState = .idle
    private(set) var entitlement: Entitlement = .unresolved
    var isPro: Bool { entitlement == .entitled }
    private(set) var isLifetime = false
    private(set) var hasSubscription = false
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
    private static let catalogLogger = Logger(subsystem: "com.koppiapp.koppi", category: "StoreKitCatalog")
    private static let catalogLifetime: Duration = .seconds(900)
    private static let automaticRetryDelay: Duration = .seconds(5)

    init(
        fetchCatalog: @escaping @MainActor () async throws -> [Product] = {
            try await Product.products(for: PurchaseManager.productIDs)
        },
        catalogTimeout: Duration = .seconds(8)
    ) {
        self.fetchCatalog = fetchCatalog
        self.catalogTimeout = catalogTimeout
        // Renewals, refunds, Ask to Buy approvals and purchases made on other devices.
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.process(result)
            }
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
        if !force, fresh, availableRegularProductIDs.count == Self.regularProductIDs.count { return nil }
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
            products = Self.productIDs.compactMap { id in
                result.first { $0.id == id && Self.hasExpectedPackageTerms($0) }
            }
            catalogLoadedAt = .now
        }
        let count = availableRegularProductIDs.count
        loadState = count == 0 ? .failed : .loaded
        let elapsed = String(describing: ContinuousClock.now - started)
        Self.catalogLogger.info("Catalog finished: \(count, privacy: .public) regular products, \(elapsed, privacy: .public)")
    }

    // Do not advertise a monthly/yearly label for a misconfigured App Store product.
    private static func hasExpectedPackageTerms(_ product: Product) -> Bool {
        if product.id == lifetimeID { return product.type == .nonConsumable }
        guard product.type == .autoRenewable,
              let period = product.subscription?.subscriptionPeriod, period.value == 1 else { return false }
        switch product.id {
        case monthlyID: return period.unit == .month
        case yearlyID, welcomeID: return period.unit == .year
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
        guard productIDs.contains(productID), revocationDate == nil, !isUpgraded else { return false }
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

    /// Whether a verified transaction grants Pro now, and when to look again.
    private static func access(of transaction: Transaction) async -> (allowed: Bool, end: Date?) {
        let expiry = transaction.expirationDate
        // Only a verified status for this same subscription can change the answer.
        guard transaction.productType == .autoRenewable, let status = await transaction.subscriptionStatus,
              case .verified(let latest) = status.transaction, latest.originalID == transaction.originalID else {
            return (allowsPro(productID: transaction.productID, expirationDate: expiry,
                              revocationDate: transaction.revocationDate, isUpgraded: transaction.isUpgraded), expiry)
        }
        var graceEnd: Date?
        if case .verified(let renewal) = status.renewalInfo { graceEnd = renewal.gracePeriodExpirationDate }
        let allowed = allowsSubscription(state: status.state, productID: transaction.productID, expirationDate: expiry,
                                         revocationDate: transaction.revocationDate, isUpgraded: transaction.isUpgraded,
                                         gracePeriodEnd: graceEnd)
        let end = status.state == .inGracePeriod ? [expiry, graceEnd].compactMap { $0 }.max() : expiry
        return (allowed, end)
    }

    static func hasActiveProEntitlement() async -> Bool {
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            if await access(of: transaction).allowed { return true }
        }
        return false
    }

    /// Production callers use the default StoreKit lookup. The injected lookup
    /// permits deterministic boundary tests without changing global purchase state.
    static func requireActivePro(lookup: @MainActor () async -> Bool = { await hasActiveProEntitlement() }) async throws {
        guard await lookup() else { throw ProAccessError.subscriptionRequired }
    }

    func refreshEntitlements() async {
        let request = UUID()
        refreshID = request
        var lifetime = false
        var latestExpiry: Date?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            let access = await Self.access(of: transaction)
            if access.allowed {
                if transaction.productID == Self.lifetimeID { lifetime = true }
                else if let end = access.end {
                    latestExpiry = max(latestExpiry ?? end, end)
                }
            }
        }
        // StoreKit enumeration suspends. A newer refresh owns the UI state.
        guard request == refreshID, !Task.isCancelled else { return }
        let now = Date.now
        let subscription = latestExpiry.map { $0 > now } ?? false
        expiryTask?.cancel()
        expiryTask = nil
        if subscription, let expiry = latestExpiry {
            // A foreground session can outlive a subscription without receiving
            // an update. Re-read verified entitlements to account for renewal.
            expiryTask = Task { [weak self] in
                let delay = max(0, expiry.timeIntervalSinceNow)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.expiryTask = nil
                await self?.refreshEntitlements()
            }
        }
        isLifetime = lifetime
        hasSubscription = subscription
        entitlement = lifetime || subscription ? .entitled : .notEntitled
        Reminders.clearLegacyTrialReminder()
    }

    /// Only verified transactions unlock anything; every transaction is finished.
    private func process(_ result: VerificationResult<Transaction>) async {
        if case .verified(let transaction) = result {
            await transaction.finish()
        }
        await refreshEntitlements()
    }
}


enum ProAccessError: LocalizedError {
    case subscriptionRequired

    var errorDescription: String? { String(localized: "Money Pro is required.") }
}
