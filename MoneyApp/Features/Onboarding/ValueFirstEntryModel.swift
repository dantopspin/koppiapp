import Foundation
import Observation

enum ValueFirstEntryPolicy {
    static var isEnabled: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "screenshotOnboardingStep") == nil
            && !ProcessInfo.processInfo.arguments.contains("-legacyOnboarding")
        #else
        return true
        #endif
    }

    static func usesLegacyDraft(hasDraft: Bool) -> Bool { hasDraft }
}

/// First-run routing and durable setup; extracted from the onboarding entry.
/// A destination UI owns the walkthrough, notifications and navigation.
@MainActor @Observable
final class ValueFirstEntryModel {
    enum Route { case checking, showcase, legacy }
    private(set) var route: Route = .checking
    private(set) var saving = false
    var saveFailed = false
    let currencyCode: String

    init(currencyCode: String) {
        self.currencyCode = Locale.commonISOCurrencyCodes.contains(currencyCode) ? currencyCode : "USD"
    }

    private func hasDraft(in store: MoneyStore) -> Bool {
        let draft = MoneySnapshot.directory.appending(path: MoneySnapshot.setupDraftName)
        return store === MoneyStore.shared && FileManager.default.fileExists(atPath: draft.path)
    }

    func prepare(in store: MoneyStore) {
        guard route == .checking else { return }
        route = ValueFirstEntryPolicy.usesLegacyDraft(hasDraft: hasDraft(in: store)) ? .legacy : .showcase
    }

    @discardableResult
    func startTracking(in store: MoneyStore, locale: Locale, isActive: Bool,
                       onTrackingFinished: @MainActor () -> Void) -> Bool {
        guard route == .showcase, !saving, isActive,
              !store.isWriteBlocked, !AppLock.shared.isLocked else { return false }
        if hasDraft(in: store) {
            route = .legacy
            return false
        }
        saving = true
        saveFailed = false
        defer { saving = false }
        guard store.beginTrackingLedger(currencyCode: currencyCode,
            accountName: AppLanguage.localized("Everyday", locale: locale)) else {
            saveFailed = true
            return false
        }
        onTrackingFinished()
        return true
    }
}

/// Nonvisual completion side effects formerly in RootView.
@MainActor
enum OnboardingCompletion {
    @discardableResult
    static func finishTracking(store: MoneyStore, router: AppRouter) -> Bool {
        guard !store.isWriteBlocked, store.plan.activation == .trackingOnly,
              let id = store.defaultCardID, store.card(id: id)?.isActive == true else { return false }
        router.resetForOnboarding()
        UserDefaults.standard.set(false, forKey: "importAfterOnboarding")
        router.onboardingCSV = nil
        UserDefaults.standard.set(store.now.timeIntervalSince1970, forKey: "today.setupDate")
        UserDefaults.standard.removeObject(forKey: "today.noBillsUntil")
        AppLock.shared.updateOnboarding(true)
        UserDefaults.standard.set(true, forKey: "hasFinishedOnboarding")
        store.publishWidgetSnapshot()
        return true
    }

    static func finishBudget(store: MoneyStore, router: AppRouter, billsDeferred: Bool) {
        router.resetForOnboarding()
        UserDefaults.standard.set(false, forKey: "hasSeenTour")
        UserDefaults.standard.set(store.now.timeIntervalSince1970, forKey: "today.setupDate")
        UserDefaults.standard.set(store.bills.isEmpty && !billsDeferred ? store.plan.end.timeIntervalSince1970 : 0, forKey: "today.noBillsUntil")
        UserDefaults.standard.set(true, forKey: "hasFinishedOnboarding")
        Task { await Reminders.reschedule(for: store) }
        store.publishWidgetSnapshot()
        if UserDefaults.standard.bool(forKey: "importAfterOnboarding") {
            UserDefaults.standard.set(false, forKey: "importAfterOnboarding")
            router.sheet = .importFile
        }
    }
}
