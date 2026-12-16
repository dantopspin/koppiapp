import Foundation

/// Setup ends on reveal. Later scenes remain available for demos and UI snapshots.
/// The number uses the selected accounts, reserve and upcoming bills.
enum OnboardingStep: Int, CaseIterable, Hashable, Comparable {
    case welcome
    case card
    case payday
    case bills
    case reveal
    case firstPayment
    case reminders
    case trial

    static func < (lhs: OnboardingStep, rhs: OnboardingStep) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static let setupCount = 4

    /// 0...3 for the setup steps that show progress dots, `nil` elsewhere.
    var setupIndex: Int? {
        switch self {
        case .card: 0
        case .payday: 1
        case .bills: 2
        case .reveal: 3
        default: nil
        }
    }

    /// Pro sits on the dark obsidian background. Welcome is light like every
    /// other step, so the first screen looks like the app it introduces.
    var isDark: Bool {
        self == .trial
    }

    var next: OnboardingStep? {
        OnboardingStep(rawValue: rawValue + 1)
    }

    var previous: OnboardingStep? {
        OnboardingStep(rawValue: rawValue - 1)
    }
}
