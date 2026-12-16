import Foundation

/// Bounded illustrative scenes; no sample ledger or capture permissions.
/// Only the first-run notification scene can request notification authorization.
enum WalkthroughScene: Int, CaseIterable, Identifiable {
    case daily, calculation, spending, bills, ready, notifications
    var id: Int { rawValue }

    static func help(for step: OnboardingStep) -> Self? {
        switch step {
        case .card, .payday: .calculation
        case .bills: .bills
        default: nil
        }
    }

    func moved(by delta: Int) -> Self? {
        guard delta == -1 || delta == 1 else { return nil }
        guard self != .notifications, let next = Self(rawValue: rawValue + delta), next != .notifications else { return nil }
        return next
    }

    var title: LocalizedStringResource {
        switch self {
        case .daily: "One number for today"
        case .calculation: "Your money, divided into days"
        case .spending: "See what happens when you spend"
        case .bills: "Keep bills separate"
        case .ready: "Make it yours"
        case .notifications: "Stay on top of your money"
        }
    }

    var detail: LocalizedStringResource {
        switch self {
        case .daily: "Koppi shows how much you can spend today from the money you already have."
        case .calculation: "Start with your current money, not future income. Set aside upcoming bills and divide the rest across your chosen days."
        case .spending: "Try a sample expense. Your daily allowance changes as you spend. Nothing here is saved."
        case .bills: "Rent and subscriptions are reserved in advance. Food and other everyday purchases come from your daily budget."
        case .ready: "Use your own balance, choose a date and add any known bills to build your budget."
        case .notifications: "Get reminders once you set up a budget. Change them anytime in Settings."
        }
    }
}

/// A short introductory showcase and more detailed, contextual setup help.
enum WalkthroughMode: Equatable {
    case showcase, detailed, firstRun

    var scenes: [WalkthroughScene] {
        switch self {
        case .showcase: [.daily, .spending, .ready]
        case .detailed: [.daily, .calculation, .spending, .bills, .ready]
        case .firstRun: [.daily, .spending, .ready, .notifications]
        }
    }

    func moved(from scene: WalkthroughScene, by delta: Int) -> WalkthroughScene? {
        guard delta == -1 || delta == 1, let index = scenes.firstIndex(of: scene),
              scenes.indices.contains(index + delta) else { return nil }
        return scenes[index + delta]
    }
}

/// Inert examples are integer minor units, not financial records.
struct WalkthroughExample {
    static let account = 100_000
    static let cash = 20_000
    static let bill = 50_000
    static let days = 14
    static let coffee = 500
    static var balance: Int { account + cash }
    static var free: Int { balance - bill }
    static var daily: Int { free / days }
    static func remaining(practiced: Bool) -> Int { daily - (practiced ? coffee : 0) }
}
