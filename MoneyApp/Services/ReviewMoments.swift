import Foundation

/// Native review policy. Reuses the previous persisted review history so an
/// upgrade cannot ask again prematurely. No UI or StoreKit dependency.
struct ReviewPromptCoordinator {
    enum Trigger: Equatable { case paymentSaved, paydayConfirmed }

    let defaults: UserDefaults
    private static let lastAskedKey = "reviewLastAsked"
    private static let lastVersionKey = "reviewLastVersion"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func isEligible(trigger: Trigger, paymentDates: [Date], remainingToday: Int,
                    onboardingComplete: Bool, isPresenting: Bool, version: String,
                    now: Date, calendar: Calendar) -> Bool {
        guard onboardingComplete, !isPresenting, remainingToday >= 0,
              paymentDates.count > 1, !version.isEmpty else { return false }
        if trigger == .paymentSaved {
            guard paymentDates.count >= 5,
                  Set(paymentDates.map { calendar.startOfDay(for: $0) }).count >= 3 else { return false }
        }
        guard defaults.string(forKey: Self.lastVersionKey) != version else { return false }
        if let last = defaults.object(forKey: Self.lastAskedKey) as? Date,
           now.timeIntervalSince(last) < 90 * 24 * 60 * 60 { return false }
        return true
    }

    /// Record the request, not whether StoreKit chooses to show a rating sheet.
    func markAsked(version: String, now: Date) {
        defaults.set(now, forKey: Self.lastAskedKey)
        defaults.set(version, forKey: Self.lastVersionKey)
    }
}
