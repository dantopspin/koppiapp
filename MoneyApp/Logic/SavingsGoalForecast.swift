import Foundation

/// A planning estimate, not a promised completion date or an automatic transfer.
enum SavingsGoalForecast {
    static func requiredMonthlyContribution(target: Money, balance: Money, today: Date, deadline: Date, calendar: Calendar) -> Money? {
        guard target.currencyCode == balance.currencyCode, target.minorUnits > 0,
              !balance.isNegative, balance.minorUnits < target.minorUnits else { return nil }
        let start = calendar.startOfDay(for: today)
        let end = calendar.startOfDay(for: deadline)
        guard let days = calendar.dateComponents([.day], from: start, to: end).day, days > 0 else { return nil }
        let remaining = target.minorUnits - balance.minorUnits
        // A standard average month (365.2425 days per year). For shorter goals,
        // never suggest saving more than the outstanding amount.
        let estimate = min(Decimal(remaining), Decimal(remaining) * Decimal(3652425) / Decimal(120000) / Decimal(days))
        var rounded = Decimal.zero
        var raw = estimate
        NSDecimalRound(&rounded, &raw, 0, .up)
        // Avoid converting a rounded Double near Int.max.
        let units = NSDecimalNumber(decimal: rounded).int64Value
        guard let minor = Int(exactly: units), minor > 0, minor <= remaining else { return nil }
        return Money(minorUnits: minor, currencyCode: target.currencyCode)
    }

    static func completionDate(target: Money, balance: Money, netContributions: Money, observedDays: Int, today: Date, calendar: Calendar) -> Date? {
        guard target.currencyCode == balance.currencyCode, target.currencyCode == netContributions.currencyCode,
              target.minorUnits > 0, !balance.isNegative else { return nil }
        let start = calendar.startOfDay(for: today)
        if balance.minorUnits >= target.minorUnits { return start }
        guard observedDays >= 30, netContributions.minorUnits > 0 else { return nil }
        let remaining = target.minorUnits - balance.minorUnits
        var estimate = Decimal(remaining) * Decimal(observedDays) / Decimal(netContributions.minorUnits)
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &estimate, 0, .up)
        // An unbounded extrapolation is not useful; avoid huge calendar arithmetic.
        guard rounded > 0, rounded <= 36_525 else { return nil }
        return calendar.date(byAdding: .day, value: NSDecimalNumber(decimal: rounded).intValue, to: start)
    }

    /// Only actual two-leg transfers count toward the observed savings pace.
    /// Opening balances, corrections and unconfirmed income are not contributions.
    static func recentContributions(card: Card, payments: [Payment], today: Date, calendar: Calendar) -> Money? {
        let end = calendar.startOfDay(for: today)
        guard let start = calendar.date(byAdding: .day, value: -90, to: end) else { return nil }
        var net = 0
        for payment in payments where payment.kind == .move && payment.date >= start && payment.date < end {
            let delta: Int
            if payment.destinationCardID == card.id, payment.cardID != card.id,
               let amount = payment.destinationAmount, amount.currencyCode == card.currencyCode, amount.minorUnits > 0 {
                delta = amount.minorUnits
            } else if payment.cardID == card.id, payment.destinationCardID != nil, payment.destinationCardID != card.id,
                      payment.amount.currencyCode == card.currencyCode, payment.amount.minorUnits > 0 {
                delta = -payment.amount.minorUnits
            } else { continue }
            let sum = net.addingReportingOverflow(delta)
            guard !sum.overflow else { return nil }
            net = sum.partialValue
        }
        return Money(minorUnits: net, currencyCode: card.currencyCode)
    }
}
