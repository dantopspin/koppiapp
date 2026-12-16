import Foundation

/// A scheduled expected recurring income (salary, freelance retainer, allowance).
/// Never counts as spendable money until explicitly confirmed as received.
struct RecurringIncome: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var amount: Money
    var cardID: Card.ID
    var category: SpendCategory
    var repeats: Bill.Repeat
    var nextExpectedDate: Date
    var isActive: Bool
    var anchorDay: Int?
    var lastConfirmedDate: Date?

    init(
        id: UUID = UUID(),
        name: String,
        amount: Money,
        cardID: Card.ID,
        category: SpendCategory = .income,
        repeats: Bill.Repeat = .monthly,
        nextExpectedDate: Date,
        isActive: Bool = true,
        lastConfirmedDate: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.amount = amount
        self.cardID = cardID
        self.category = category
        self.repeats = repeats
        self.nextExpectedDate = nextExpectedDate
        self.isActive = isActive
        self.lastConfirmedDate = lastConfirmedDate
    }

    func resolvedAnchorDay(calendar: Calendar) -> Int {
        if let anchorDay { return anchorDay }
        let day = calendar.component(.day, from: nextExpectedDate)
        // A legacy schedule may still have its unclamped January occurrence.
        guard let lastConfirmedDate,
              calendar.isDate(CycleRoller.nextDueDate(after: lastConfirmedDate, repeats: repeats, calendar: calendar),
                              inSameDayAs: nextExpectedDate) else { return day }
        return max(day, calendar.component(.day, from: lastConfirmedDate))
    }

    func nextDate(after date: Date, calendar: Calendar) -> Date {
        let months: Int
        switch repeats {
        case .weekly, .everyTwoWeeks:
            return CycleRoller.nextDueDate(after: date, repeats: repeats, calendar: calendar)
        case .monthly: months = 1
        case .everyThreeMonths: months = 3
        case .yearly: months = 12
        }
        return PayRhythm.monthlyBoundary(from: date, by: months,
                                         anchorDay: resolvedAnchorDay(calendar: calendar),
                                         calendar: calendar)
    }
}
