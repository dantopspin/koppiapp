import Foundation

/// Stable preference keys, independent of financial records and app version.
enum TutorialFeature: String, CaseIterable {
    case today, history, plan, bills, savings, subscriptions, debts, limits, voice

    /// These tutorials explicitly teach allowance/cycle behavior or features
    /// that are not yet available to a tracking-only ledger.
    var requiresActivatedBudget: Bool {
        switch self {
        case .today, .plan, .savings, .debts, .limits: true
        case .history, .bills, .subscriptions, .voice: false
        }
    }

    static func replayOrder(hasActivatedBudget: Bool) -> [Self] {
        allCases.filter { hasActivatedBudget || !$0.requiresActivatedBudget }
    }

    var planDestination: PlanDestination? {
        switch self {
        case .bills: .upcomingBills
        case .savings: .savingsGoals
        case .subscriptions: .subscriptions
        case .debts: .debts
        case .limits: .categoryLimits
        default: nil
        }
    }

    var replayTab: AppTab {
        switch self {
        case .today: .today
        case .history: .history
        default: .plan
        }
    }
}

enum TutorialOutcome: Equatable {
    case completed, skipped, interrupted
}

enum TutorialProgress {
    static let reminderKey = "tutorial.settingsReminderSeen"

    static func key(_ feature: TutorialFeature) -> String {
        feature == .today ? "hasSeenTour" : "tutorial.seen." + feature.rawValue
    }

    static func seen(_ feature: TutorialFeature, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key(feature))
    }

    /// Returns whether to show the one-time replay reminder. Skips never show it.
    static func record(_ feature: TutorialFeature, outcome: TutorialOutcome,
                       defaults: UserDefaults = .standard,
                       manualReplay: Bool = false, offerReminder: Bool = true) -> Bool {
        guard outcome != .interrupted else { return false }
        defaults.set(true, forKey: key(feature))
        guard offerReminder, !manualReplay, outcome == .completed, !defaults.bool(forKey: reminderKey) else { return false }
        defaults.set(true, forKey: reminderKey)
        return true
    }
}

/// One shared host around each feature's existing view hierarchy. No permanent UI.
