import Foundation

/// The "You can spend today" result. All amounts are minor units in the plan currency.
struct DailyAllowance: Equatable, Sendable {
    /// A: fixed at the start of the day so it doesn't jump while you spend.
    let dailyAmount: Int
    /// Today's everyday spending (payments not linked to a bill).
    let spentToday: Int
    /// D: days left in the period, including today.
    let daysLeft: Int
    /// When over, the new daily number for tomorrow. `nil` on the last day.
    let tomorrowAmount: Int?
    var isEstimate: Bool = false

    /// What the ring shows. Negative means over.
    var remainingToday: Int { dailyAmount.subtractingClamped(spentToday) }
    var isOver: Bool { remainingToday < 0 }

    /// Share of today's money still left, 0...1, for the ring.
    var ringProgress: Double {
        guard dailyAmount > 0 else { return 0 }
        return min(1, max(0, Double(remainingToday) / Double(dailyAmount)))
    }
}
