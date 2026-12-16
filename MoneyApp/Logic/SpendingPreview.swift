import Foundation

/// A one-off purchase from the plan. Keep the observed daily pace fixed so the
/// hypothetical purchase isn't repeated on every remaining day.
struct SpendingPreview: Equatable {
    let today: Int
    let tomorrow: Int?
    let projectedLeft: Int
    let monthEndLeft: Int?
    let afterBills: Int
    let reserveAtRisk: Int
    let shortfall: Int
    /// Illustrative sensitivity, not a confidence interval.
    let slowerPaceLeft: Int?
    let fasterPaceLeft: Int?

    init?(amount: Int, allowance: DailyAllowance, forecast: PaydayForecast, setAside: Int,
          extraSavings: Int = 0, delay: Int = 0, extraBills: Int = 0) {
        guard amount >= 0, extraSavings >= 0, extraBills >= 0, (0...14).contains(delay),
              allowance.daysLeft > 0, allowance.daysLeft <= Int.max - delay,
              !allowance.isEstimate, forecast.isReliable, forecast.everydayPace >= 0 else { return nil }
        let days = allowance.daysLeft + delay
        func exact(_ value: Decimal) -> Int? {
            guard !value.isNaN, value >= Decimal(Int.min), value <= Decimal(Int.max) else { return nil }
            return NSDecimalNumber(decimal: value).intValue
        }
        let funds = Decimal(forecast.afterBills) - Decimal(extraSavings) - Decimal(extraBills)
        let daily: Int
        if extraSavings == 0 && delay == 0 && extraBills == 0 {
            daily = allowance.dailyAmount
        } else {
            guard let basis = exact(funds + Decimal(allowance.spentToday)) else { return nil }
            daily = AllowanceCalculator.divideRounded(basis, by: days)
        }
        guard let todayValue = exact(Decimal(daily) - Decimal(allowance.spentToday) - Decimal(amount)),
              let left = exact(funds - Decimal(amount)),
              let closing = exact(Decimal(forecast.projectedLeft) - Decimal(amount) - Decimal(extraSavings)
                  - Decimal(extraBills) - Decimal(forecast.everydayPace) * Decimal(delay)),
              let deficit = exact(max(Decimal.zero, -Decimal(left))) else { return nil }
        today = todayValue
        afterBills = left
        tomorrow = days > 1 ? AllowanceCalculator.divideRounded(left, by: days - 1) : nil
        monthEndLeft = forecast.monthEndLeft.flatMap { exact(Decimal($0) - Decimal(amount) - Decimal(extraSavings)) }
        projectedLeft = closing
        let reserve = min(Decimal(deficit), Decimal(max(0, setAside)) + Decimal(extraSavings))
        guard let risk = exact(reserve) else { return nil }
        reserveAtRisk = risk
        shortfall = deficit - risk
        // Vary only future everyday spending; never repeat the purchase or bills.
        // Use the rounded daily rate consistently and reject out-of-range results.
        func scenario(_ percent: Int) -> Int? {
            guard !forecast.isEarlyGuess else { return nil }
            var raw = Decimal(forecast.everydayPace) * Decimal(percent) / 100
            var rounded = Decimal.zero
            NSDecimalRound(&rounded, &raw, 0, .plain)
            let result = Decimal(closing) + (Decimal(forecast.everydayPace) - rounded) * Decimal(days - 1)
            guard !result.isNaN, result >= Decimal(Int.min), result <= Decimal(Int.max) else { return nil }
            return NSDecimalNumber(decimal: result).intValue
        }
        slowerPaceLeft = scenario(80)
        fasterPaceLeft = scenario(120)
    }
}

extension Payment {
    /// A warning only. Same-day merchant repeats can be legitimate purchases.
    func hasLikelyDuplicate(in payments: [Payment], calendar: Calendar) -> Bool {
        guard kind != .move, billID == nil, let day = calendar.dateInterval(of: .day, for: date) else { return false }
        let key = MerchantRule.normalized(note)
        return payments.reversed().contains { other in
            guard other.id != id, other.kind == kind, other.cardID == cardID,
                  other.amount == amount, other.date >= day.start, other.date < day.end,
                  other.billID == nil, MerchantRule.normalized(other.note) == key else { return false }
            return !key.isEmpty || (category == other.category && abs(other.date.timeIntervalSince(date)) <= 120)
        }
    }
}
