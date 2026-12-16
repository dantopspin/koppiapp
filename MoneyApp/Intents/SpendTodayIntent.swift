import AppIntents
import Foundation

/// External disclosures cannot rely on an unlocked in-app view: Siri and Shortcuts
/// may run in the background or retain results outside Koppi's privacy boundary.
@MainActor
enum ExternalFinancePrivacy {
    static func allowsDisclosure(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: AppLock.storageKey)
            && !defaults.bool(forKey: "today.maskBalances")
    }
}

/// "Hey Siri, how much can I spend today in Koppi?"
struct SpendTodayIntent: AppIntent {
    static let title: LocalizedStringResource = "How much can I spend today"
    static let description = IntentDescription("Says today's bill-aware daily number.")

    @MainActor
    static func isReady(
        in store: MoneyStore,
        hasFinishedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasFinishedOnboarding")
    ) -> Bool {
        hasFinishedOnboarding && !store.isWriteBlocked && store.hasActivatedBudget
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let store = MoneyStore.shared
        guard !store.isWriteBlocked else { throw CocoaError(.fileReadUnknown) }
        guard Self.isReady(in: store) else {
            return .result(value: "", dialog: "Open Koppi to finish setting up your plan first.")
        }
        guard ExternalFinancePrivacy.allowsDisclosure() else {
            return .result(value: "", dialog: "Open Koppi to view your finances.")
        }
        let oldEnd = store.plan.end
        let oldLimit = store.plan.limit
        store.refreshLiveClock(force: true)
        if store.plan.end != oldEnd || store.plan.limit != oldLimit { try store.commitDurably() }
        guard let allowance = store.availableAllowance, !allowance.isEstimate else {
            return .result(value: "", dialog: "Open Koppi to view your finances.")
        }
        let amount = Money(minorUnits: allowance.remainingToday, currencyCode: store.currencyCode).magnitude.formatted()
        let dialog: IntentDialog = allowance.isOver
            ? "You're \(amount) over today."
            : "You can spend \(amount) today."
        return .result(value: amount, dialog: dialog)
    }
}
