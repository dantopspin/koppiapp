import Foundation

/// A pay cycle that has ended, kept so the app can say how it went.
struct CycleSummary: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var start: Date
    /// The payday that closed it.
    var end: Date
    /// L for that cycle.
    var limit: Money
    /// Counted spending dated inside it.
    var spent: Money
    var billsPaid: Int
    var billsDue: Int
    /// Nil for older snapshots where completeness was not recorded.
    var hasUnpricedPayments: Bool?

    func spendingChange(from previous: CycleSummary?, calendar: Calendar) -> Money? {
        guard let previous, previous.end == start, previous.start < previous.end, start < end,
              days(calendar: calendar) == previous.days(calendar: calendar),
              hasUnpricedPayments == false, previous.hasUnpricedPayments == false,
              spent.currencyCode == previous.spent.currencyCode, previous.spent.minorUnits > 0,
              spent.minorUnits != previous.spent.minorUnits else { return nil }
        return Money(minorUnits: spent.minorUnits.subtractingClamped(previous.spent.minorUnits),
                     currencyCode: spent.currencyCode)
    }

    init(
        id: UUID = UUID(),
        start: Date,
        end: Date,
        limit: Money,
        spent: Money,
        billsPaid: Int,
        billsDue: Int
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.limit = limit
        self.spent = spent
        self.billsPaid = billsPaid
        self.billsDue = billsDue
    }

    /// What was left when it closed. Negative means more went out than the cycle held.
    var leftOver: Money {
        Money(minorUnits: limit.minorUnits.subtractingClamped(spent.minorUnits), currencyCode: limit.currencyCode)
    }

    var isOver: Bool { leftOver.minorUnits < 0 }

    func days(calendar: Calendar) -> Int {
        max(1, calendar.dateComponents([.day], from: start, to: end).day ?? 1)
    }
}
