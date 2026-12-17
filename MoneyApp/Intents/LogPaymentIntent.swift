import AppIntents
import Foundation

/// Log money out from Siri, Shortcuts, Spotlight or the Action button.
/// Accepts a whole sentence too: "coffee 4.50 and taxi 12".
struct LogPaymentIntent: AppIntent {
    static let title: LocalizedStringResource = "Log a payment"
    static let description = IntentDescription("Adds money out, then says what's left for today.")

    @Parameter(title: "What you spent", description: "For example: coffee 4.50, taxi 12")
    var sentence: String

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$sentence)")
    }

    @MainActor
    static func parse(_ sentence: String, in store: MoneyStore) -> [SpokenPayment] {
        // An immediate intent has no review sheet: never save just the parseable subset.
        SpokenPaymentParser.review(sentence, fractionDigits: CurrencyInfo.fractionDigits(for: store.defaultCard?.currencyCode ?? store.currencyCode)) ?? []
    }

    @MainActor
    static func isReady(
        in store: MoneyStore,
        hasFinishedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasFinishedOnboarding")
    ) -> Bool {
        hasFinishedOnboarding && !store.isWriteBlocked && !store.cards.isEmpty
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = MoneyStore.shared
        guard !store.isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
        guard Self.isReady(in: store) else {
            return .result(dialog: "Open Koppi to finish setting up your plan first.")
        }
        store.refreshTransactionClock()
        let items = Self.parse(sentence, in: store)
        guard !items.isEmpty, let cardID = store.defaultCard?.id else {
            return .result(dialog: "I couldn't understand every payment. Nothing was saved. Try \"coffee 4.50\".")
        }
        let prior = store.snapshot
        guard store.saveSpoken(items, cardID: cardID, persistImmediately: false) else {
            return .result(dialog: "I couldn't save those payments. Open Koppi to check your cards and amounts.")
        }
        // Keep mutation, durable write and rollback in one actor turn.
        try store.commitPaymentChanges(restoring: prior)
        guard ExternalFinancePrivacy.allowsDisclosure(), store.hasActivatedBudget else {
            return .result(dialog: "Saved.")
        }
        let left = Money(minorUnits: store.allowance.remainingToday, currencyCode: store.currencyCode)
        let leftText = left.magnitude.formatted()
        let dialog: IntentDialog = left.isNegative
            ? "Saved. You're \(leftText) over today."
            : "Saved. You can still spend \(leftText) today."
        return .result(dialog: dialog)
    }
}
