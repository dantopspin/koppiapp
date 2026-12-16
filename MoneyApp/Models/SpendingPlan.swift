import Foundation

/// A tracking ledger can exist before its owner confirms a budget. A zero
/// amount or a valid-looking date is not evidence of budget activation.
enum BudgetActivationState: String, Codable, Hashable, Sendable {
    case trackingOnly, active
}

/// One pay cycle: the money between one payday and the next.
///
/// It is not a one-off. When `end` arrives `CycleRoller` closes it and opens the
/// next one, so the daily number keeps being true without anyone maintaining it.
struct SpendingPlan: Hashable, Codable, Sendable {
    /// L: this period's plan.
    var limit: Money
    /// First day of the period.
    var start: Date
    /// The day the next period starts (exclusive), usually payday.
    var end: Date
    /// "What for" limits, in the plan's currency.
    var categoryLimits: [SpendCategory: Int]
    /// Money put aside before payday, in minor units of the plan currency. It comes
    /// out of every day's number. Optional so plans saved before it existed still load.
    var setAside: Int?
    /// How often payday comes round. `nil` in plans saved before cycles rolled
    /// over; the roller fills it in from the cycle's own length.
    var rhythm: PayRhythm?
    /// Intended monthly payday, independent of a short month's actual payday.
    /// Optional for older snapshots; resolve with the ledger calendar before rolling.
    var monthlyAnchorDay: Int?
    /// Spendable cash in the plan's currency when this cycle opened.
    ///
    /// `limit` is this plus money that has arrived since, so a refund or a side
    /// payment raises the daily number. `nil` in plans saved before the limit was
    /// derived: those keep the figure that was typed in.
    var cycleOpeningCash: Int?
    /// Persisted prompt state; nil for existing snapshots and after dismissal.
    var pendingPaydayIncome: Money?
    /// Nil is the legacy representation, resolved using ledger context rather
    /// than amount or date. New tracking-only ledgers must set this explicitly.
    var activation: BudgetActivationState?

    init(
        limit: Money,
        start: Date,
        end: Date,
        categoryLimits: [SpendCategory: Int] = [:],
        rhythm: PayRhythm? = nil,
        cycleOpeningCash: Int? = nil,
        monthlyAnchorDay: Int? = nil,
        activation: BudgetActivationState? = nil
    ) {
        self.limit = limit
        self.start = start
        self.end = end
        self.categoryLimits = categoryLimits
        self.rhythm = rhythm
        self.cycleOpeningCash = cycleOpeningCash
        self.monthlyAnchorDay = monthlyAnchorDay
        self.activation = activation
    }

    /// Inert compatibility placeholder for a future tracking-first entry route.
    /// No callers may persist it until all budget and balance consumers are gated.
    static func trackingPlaceholder(currencyCode: String, now: Date, calendar: Calendar) -> Self {
        let start = calendar.startOfDay(for: now)
        return Self(limit: .zero(currencyCode), start: start, end: start,
                    activation: .trackingOnly)
    }

    /// Missing legacy anchors are resolved in the caller's calendar, never UTC by guess.
    func resolvedMonthlyAnchor(calendar: Calendar) -> Int {
        if let monthlyAnchorDay, (1...31).contains(monthlyAnchorDay) { return monthlyAnchorDay }
        return calendar.component(.day, from: end)
    }

    var currencyCode: String { limit.currencyCode }

    /// What the daily number is shared out from: the plan less what's put aside.
    var spendable: Int { limit.minorUnits.subtractingClamped(setAside ?? 0) }

    func contains(_ date: Date) -> Bool {
        date >= start && date < end
    }

    /// How many days this cycle runs for. Never below 1.
    func days(calendar: Calendar) -> Int {
        max(1, calendar.dateComponents([.day], from: start, to: end).day ?? 1)
    }

    /// True once payday has passed and the cycle is waiting to be rolled.
    func hasEnded(by now: Date, calendar: Calendar) -> Bool {
        calendar.startOfDay(for: now) >= calendar.startOfDay(for: end)
    }
}
