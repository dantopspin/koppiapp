import Foundation

/// The binding money rules from the spec ("You can spend today").
///
///     A = (L − K − S_before − B_unpaid) ÷ D
///
/// - L: this period's plan.
/// - K: money put aside before payday (Plan's split). 0 when nothing is.
/// - S_before: counted spending dated before today.
/// - B_unpaid: bills due from today to period end that were unpaid at the start of
///   today, including every bill due today. Paying a bill due today doesn't lower
///   the number, because it was already in B_unpaid.
/// - D: days left, including today.
///
/// You can spend today = A − today's everyday spending.
/// Precomputed constant terms for O(1) `PlanSplitSection` drag previews at 120 Hz.
/// Only used when `isEstimate == false` (no unresolved foreign-currency holds).
struct AllowancePreviewBasis: Equatable, Sendable {
    let limitMinorUnits: Int
    let spentBefore: Int
    let unpaidAtStartOfDay: Int
    let daysLeft: Int

    func dailyAmount(setAside: Int) -> Int {
        let spendable = limitMinorUnits.subtractingClamped(max(0, setAside))
        return AllowanceCalculator.dailyAmount(
            limit: spendable,
            spentBefore: spentBefore,
            unpaidBills: unpaidAtStartOfDay,
            daysLeft: daysLeft
        )
    }
}

enum AllowanceCalculator {
    static func previewBasis(
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> AllowancePreviewBasis? {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let inPlan = payments.filter { plan.contains($0.date) && $0.isSpending && $0.date < tomorrow }
        let unresolved = inPlan.contains { $0.hasUnresolvedAllowanceValue(in: plan.currencyCode, rates: rates) }
            || bills.contains { $0.dueDate < plan.end && ($0.paidOn.map { $0 >= today } ?? true) && $0.isValuationPending(planCurrency: plan.currencyCode) && rates?.convert($0.amount, to: plan.currencyCode) == nil }
        guard !unresolved else { return nil }
        let hold = max(0, plan.spendable)
        let spentBefore = inPlan
            .filter { $0.date < today }
            .map { $0.allowanceUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold) }
            .clampedSum
        let unpaidAtStartOfDay = bills
            .filter { $0.dueDate < plan.end && ($0.paidOn.map { $0 >= today } ?? true) }
            .reduce(0) { $0.addingClamped($1.reservedUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)) }
        let days = daysLeft(from: today, to: plan.end, calendar: calendar)
        return AllowancePreviewBasis(
            limitMinorUnits: plan.limit.minorUnits,
            spentBefore: spentBefore,
            unpaidAtStartOfDay: unpaidAtStartOfDay,
            daysLeft: days
        )
    }

    static func compute(
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> DailyAllowance {
        computeWithPool(plan: plan, payments: payments, bills: bills, now: now,
                        calendar: calendar, rates: rates).allowance
    }

    /// Widget consumers need both results for the same day. Reuse the exact
    /// start-of-day inputs rather than scanning the ledger a second time.
    static func computeWithPool(
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> (allowance: DailyAllowance, remainingPool: Int?) {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let inPlan = payments.filter { plan.contains($0.date) && $0.isSpending && $0.date < tomorrow }

        let hold = max(0, plan.spendable)
        func units(_ payment: Payment) -> Int {
            payment.allowanceUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)
        }
        func reserve(_ bill: Bill) -> Int {
            bill.reservedUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)
        }
        let unresolved = inPlan.contains { $0.hasUnresolvedAllowanceValue(in: plan.currencyCode, rates: rates) }
            || bills.contains { $0.dueDate < plan.end && ($0.paidOn.map { $0 >= today } ?? true) && $0.isValuationPending(planCurrency: plan.currencyCode) && rates?.convert($0.amount, to: plan.currencyCode) == nil }
        let spentBefore = inPlan.filter { $0.date < today }.map(units).clampedSum
        let unpaidAtStartOfDay = bills
            .filter { $0.dueDate < plan.end }
            .filter { bill in
                guard let paidOn = bill.paidOn else { return true }
                return paidOn >= today
            }
            .reduce(0) { $0.addingClamped(reserve($1)) }
        let days = daysLeft(from: today, to: plan.end, calendar: calendar)

        let daily = dailyAmount(
            limit: plan.spendable,
            spentBefore: spentBefore,
            unpaidBills: unpaidAtStartOfDay,
            daysLeft: days
        )

        let todays = inPlan.filter { $0.date >= today && $0.date < tomorrow }
        var reservedBills: [Bill.ID: Bill] = [:]
        for bill in bills where bill.dueDate < plan.end && (bill.paidOn.map { $0 >= today } ?? true) {
            reservedBills[bill.id] = bill
        }
        let everydayToday = todays.reduce(0) { total, payment in
            guard let id = payment.billID, let bill = reservedBills[id] else {
                return total.addingClamped(units(payment))
            }
            return total.addingClamped(units(payment).subtractingClamped(reserve(bill)))
        }

        var tomorrowAmount: Int?
        if daily.subtractingClamped(everydayToday) < 0, days > 1 {
            let spentThroughToday = spentBefore.addingClamped(todays.map(units).clampedSum)
            let stillUnpaid = bills
                .filter { !$0.isPaid && $0.dueDate < plan.end }
                .reduce(0) { $0.addingClamped(reserve($1)) }
            tomorrowAmount = dailyAmount(
                limit: plan.spendable,
                spentBefore: spentThroughToday,
                unpaidBills: stillUnpaid,
                daysLeft: days - 1
            )
        }

        // Unknown linked amounts must never release a hold into spendable funds.
        let safeDaily = unresolved ? min(daily, max(0, everydayToday)) : daily
        let allowance = DailyAllowance(dailyAmount: safeDaily, spentToday: everydayToday, daysLeft: days, tomorrowAmount: unresolved ? tomorrowAmount.map { min(0, $0) } : tomorrowAmount, isEstimate: unresolved)
        let pool = unresolved ? nil : plan.spendable.subtractingClamped(spentBefore).subtractingClamped(unpaidAtStartOfDay)
        return (allowance, pool)
    }

    /// Remaining spendable pool at the start of `now`'s day (`L - K - S_before - B_unpaid`).
    /// Returns `nil` when unvalued foreign-currency obligations are holding funds.
    static func remainingPool(
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> Int? {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let inPlan = payments.filter { plan.contains($0.date) && $0.isSpending && $0.date < tomorrow }
        let unresolved = inPlan.contains { $0.hasUnresolvedAllowanceValue(in: plan.currencyCode, rates: rates) }
            || bills.contains { $0.dueDate < plan.end && ($0.paidOn.map { $0 >= today } ?? true) && $0.isValuationPending(planCurrency: plan.currencyCode) && rates?.convert($0.amount, to: plan.currencyCode) == nil }
        guard !unresolved else { return nil }
        let hold = max(0, plan.spendable)
        let spentBefore = inPlan
            .filter { $0.date < today }
            .map { $0.allowanceUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold) }
            .clampedSum
        let unpaidAtStartOfDay = bills
            .filter { $0.dueDate < plan.end }
            .filter { bill in
                guard let paidOn = bill.paidOn else { return true }
                return paidOn >= today
            }
            .reduce(0) { $0.addingClamped($1.reservedUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)) }
        return plan.spendable.subtractingClamped(spentBefore).subtractingClamped(unpaidAtStartOfDay)
    }

    /// A, rounded half away from zero to the nearest minor unit
    /// (the spec's worked example: £700 ÷ 13 = £53.85).
    static func dailyAmount(limit: Int, spentBefore: Int, unpaidBills: Int, daysLeft: Int) -> Int {
        divideRounded(limit.subtractingClamped(spentBefore).subtractingClamped(unpaidBills), by: max(1, daysLeft))
    }

    /// Days from `today` up to `end` (exclusive), counting today. Never below 1.
    static func daysLeft(from today: Date, to end: Date, calendar: Calendar) -> Int {
        let endDay = calendar.startOfDay(for: end)
        let days = calendar.dateComponents([.day], from: today, to: endDay).day ?? 1
        return max(1, days)
    }

    /// Integer division rounded half away from zero.
    static func divideRounded(_ numerator: Int, by denominator: Int) -> Int {
        precondition(denominator > 0, "Divide by a positive number of days")
        let quotient = numerator / denominator
        let remainder = numerator % denominator
        // Compare against ceil(denominator / 2) rather than doubling the
        // remainder, which overflows on an amount near the end of Int.
        guard abs(remainder) >= denominator / 2 + denominator % 2 else { return quotient }
        return quotient + (numerator < 0 ? -1 : 1)
    }
}

extension Array where Element == Payment {
    /// The payments the daily number sees: not those paid from a card such as savings.
    func countedTowardDailyNumber(cards: [Card]) -> [Payment] {
        let skipped = Set(cards.filter(\.skipsDailyNumber).map(\.id))
        guard !skipped.isEmpty else { return self }
        return filter { $0.kind != .moneyOut || !skipped.contains($0.cardID) }
    }
}

extension Sequence where Element == Payment {
    /// Sum of plan-currency amounts.
    var sum: Int {
        reduce(0) { $0.addingClamped($1.planAmount.minorUnits) }
    }
}
