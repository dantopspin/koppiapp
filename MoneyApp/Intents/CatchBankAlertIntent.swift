import AppIntents
import ActivityKit
import Foundation

struct CatchBankAlertIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Catch a bank alert"
    static let description = IntentDescription("Koppi Pro: reviews a supported outgoing bank message on this device and adds a payment to your Check list.")
    static let isDiscoverable = true

    @Parameter(title: "Message text")
    var message: String

    @Parameter(title: "Currency for bare dollar amounts", description: "For example USD or CAD. Leave empty if your bank always includes a currency code.")
    var dollarCurrencyCode: String?

    @MainActor
    func perform() async throws -> some IntentResult {
        let store = MoneyStore.shared
        let generation = store.ledgerGeneration
        try await Self.execute(message: message, store: store, dollarCurrencyCode: dollarCurrencyCode)
        await KoppiPulse.afterCapture(store: store, generation: generation)
        return .result()
    }

    @MainActor
    static func execute(
        message: String,
        store: MoneyStore,
        dollarCurrencyCode: String? = nil,
        hasFinishedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasFinishedOnboarding"),
        isPro: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() }
    ) async throws {
        let generation = store.ledgerGeneration
        try await CatchApplePayIntent.authorizeCapture(lookup: isPro)
        guard generation == store.ledgerGeneration else { throw CocoaError(.userCancelled) }
        guard CatchApplePayIntent.isReady(in: store, hasFinishedOnboarding: hasFinishedOnboarding),
              let capture = BankAlertParser.parse(message, dollarCurrencyCode: dollarCurrencyCode) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        store.refreshTransactionClock()
        let prior = store.snapshot
        guard store.catchPayment(
            amount: capture.amount,
            merchant: capture.merchant ?? AppLanguage.localized("Bank alert"),
            source: .bankAlert,
            cardLastFour: capture.cardLastFour,
            persistImmediately: false,
            bankAlertEvidence: capture.evidence
        ) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        // Keep mutation, durable write and rollback in one actor turn.
        try store.commitPaymentChanges(restoring: prior)
    }
}
