import Foundation

/// One row per open recurring series, not one row per materialized occurrence.
struct SubscriptionSummary {
    let active: [Bill]
    let monthly: Money?
    let annual: Money?
    let isEstimate: Bool

    init(bills: [Bill], today: Date, currencyCode: String, rates: RateTable?, calendar: Calendar = .current) {
        active = Dictionary(grouping: bills, by: \.recurringID).values.compactMap { group in
            guard !group.contains(where: { $0.seriesClosed == true }),
                  let latest = group.max(by: { $0.dueDate < $1.dueDate }),
                  latest.isSubscription == true else { return nil }
            if let next = group.filter({ !$0.isPaid && $0.dueDate >= today }).min(by: { $0.dueDate < $1.dueDate }) { return next }
            let horizon = calendar.date(byAdding: .day, value: 1, to: max(today, latest.dueDate)) ?? today
            return CycleRoller.materialize(group, before: horizon, calendar: calendar)
                .filter { !$0.isPaid && $0.dueDate >= today }.min(by: { $0.dueDate < $1.dueDate })
        }.sorted {
            if $0.dueDate == $1.dueDate { return $0.id.uuidString < $1.id.uuidString }
            return $0.dueDate < $1.dueDate
        }
        isEstimate = active.contains { $0.amount.currencyCode != currencyCode }
        var total = Decimal.zero
        for bill in active {
            let value: Money?
            if bill.amount.currencyCode == currencyCode {
                value = bill.amount
            } else {
                value = rates?.convert(bill.amount, to: currencyCode)
            }
            guard let value, value.minorUnits > 0 else {
                monthly = nil
                annual = nil
                return
            }
            let frequency: Decimal = switch bill.repeats {
            case .weekly: 52
            case .everyTwoWeeks: 26
            case .monthly: 12
            case .everyThreeMonths: 4
            case .yearly: 1
            }
            total += value.decimalValue * frequency
        }
        monthly = Money.checked(major: total / 12, currencyCode: currencyCode)
        annual = Money.checked(major: total, currencyCode: currencyCode)
    }
}
