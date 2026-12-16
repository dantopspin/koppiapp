import Foundation

/// "By payday you'll have £X" and the plan's pace: the app's one baseline forecast.
///
/// Read it through `MoneyStore.forecast` (cached per revision). Charts, the purchase
/// preview, financial recaps, the bill reminder and insight suggestions all use it;
/// `SpendingPreview` only subtracts its own hypotheticals (purchase, savings, a later
/// payday and the bills that brings). Savings-goal completion answers a different question.
///
/// Inputs, all in the plan currency, all from the live ledger:
/// - Plan: limit less what's set aside (`SpendingPlan.spendable`). Income isn't counted:
///   the plan is the budget, and money not yet received never raises it.
/// - Spending so far: every money-out payment in the cycle up to the end of today, on
///   any card, archived ones included, bill payments included. Moves between cards
///   (credit-card repayments) aren't spending, so a card purchase counts once.
/// - Unpaid bills due before payday. A paid bill is out of this and in spending instead,
///   so it's never deducted twice.
/// - Everyday pace: non-bill spending ÷ days tracked, from the later of the cycle start
///   and the first payment (people who start mid-cycle), through today.
/// - Days after today until payday, counted in the user's calendar (DST-safe). On the
///   last day there are none, so the forecast is what's left after bills.
/// Foreign amounts use their frozen plan value; unvalued ones hold funds like the allowance.
/// Arithmetic clamps rather than overflows.
struct PaydayForecast: Equatable, Sendable {
    /// Plan left at payday if you keep your current pace. Negative means over.
    let projectedLeft: Int
    /// Everyday spending per tracked day.
    let everydayPace: Int
    let trackedDays: Int
    /// Exact plan funds after recorded spending, unpaid bills and the reserve.
    var afterBills: Int = 0
    /// Only show month-end when it falls inside the active cycle. Never assume
    /// next cycle's income or roll the current reserve into a different plan.
    var monthEndLeft: Int? = nil
    /// Missing valuations or overflowing totals cannot support a confident projection.
    var isReliable = true
    /// Date-aware projection of plan funds, not a bank-account balance.
    var firstShortfallDay: Date? = nil
    /// Fewer than 7 tracked days: the UI says "Early guess".
    var isEarlyGuess: Bool { trackedDays < PaydayForecast.minimumTrackedDays }
    var isOnTrack: Bool { isReliable && projectedLeft >= 0 }

    static let minimumTrackedDays = 7
    /// Biggest day, weekday share and comparisons need this many payments too.
    static let minimumPaymentsForInsights = 10

    /// Projected spending = spending so far + unpaid bills + everyday pace × days left after today.
    /// Everyday pace = everyday spending ÷ days tracked, from the later of period start
    /// and your first payment, bills excluded.
    static func compute(
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> PaydayForecast {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let hold = max(0, plan.spendable)
        var reliable = !plan.limit.minorUnits.subtractingReportingOverflow(plan.setAside ?? 0).overflow
        func add(_ lhs: Int, _ rhs: Int) -> Int {
            let result = lhs.addingReportingOverflow(rhs)
            if result.overflow { reliable = false }
            return lhs.addingClamped(rhs)
        }
        func subtract(_ lhs: Int, _ rhs: Int) -> Int {
            if lhs.subtractingReportingOverflow(rhs).overflow { reliable = false }
            return lhs.subtractingClamped(rhs)
        }
        func multiply(_ lhs: Int, _ rhs: Int) -> Int {
            if lhs.multipliedReportingOverflow(by: rhs).overflow { reliable = false }
            return lhs.multipliedClamped(by: rhs)
        }
        var spentSoFar = 0
        var everyday = 0
        var firstPayment: Date?
        for payment in payments where plan.contains(payment.date) && payment.date < tomorrow {
            firstPayment = min(firstPayment ?? payment.date, payment.date)
            guard payment.isSpending else { continue }
            let units = payment.allowanceUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)
            if payment.amount.currencyCode != plan.currencyCode &&
                (payment.isConversionPending(planCurrency: plan.currencyCode) || payment.planAmount.currencyCode != plan.currencyCode) {
                reliable = false
            }
            if units < 0 { reliable = false }
            spentSoFar = add(spentSoFar, units)
            if payment.isEveryday { everyday = add(everyday, units) }
        }

        let nextMonth = calendar.dateInterval(of: .month, for: today)?.end
        var unpaid = 0
        var unpaidThisMonth = 0
        var dueByDay: [Date: Int] = [:]
        for bill in bills where !bill.isPaid && bill.dueDate < plan.end {
            let value = bill.reservedUnits(in: plan.currencyCode, rates: rates, unresolvedHold: hold)
            if (bill.isValuationPending(planCurrency: plan.currencyCode) && rates?.convert(bill.amount, to: plan.currencyCode) == nil) || value < 0 { reliable = false }
            unpaid = add(unpaid, value)
            let day = max(today, calendar.startOfDay(for: bill.dueDate))
            dueByDay[day] = add(dueByDay[day, default: 0], value)
            if let nextMonth, bill.dueDate < nextMonth { unpaidThisMonth = add(unpaidThisMonth, value) }
        }

        let trackingStart = calendar.startOfDay(for: max(plan.start, firstPayment ?? today))
        let trackedDays = max(1, (calendar.dateComponents([.day], from: trackingStart, to: today).day ?? 0) + 1)

        let pace = AllowanceCalculator.divideRounded(everyday, by: trackedDays)
        let daysAfterToday = AllowanceCalculator.daysLeft(from: today, to: plan.end, calendar: calendar) - 1

        let projected = add(add(spentSoFar, unpaid), multiply(pace, max(0, daysAfterToday)))
        let hasAnyPayment = firstPayment != nil
        var monthEndLeft: Int?
        if let nextMonth, nextMonth < plan.end {
            let days = AllowanceCalculator.daysLeft(from: today, to: nextMonth, calendar: calendar) - 1
            monthEndLeft = subtract(subtract(subtract(plan.spendable, spentSoFar), unpaidThisMonth), multiply(pace, days))
        }
        let closing = subtract(plan.spendable, projected)
        let afterBills = subtract(subtract(plan.spendable, spentSoFar), unpaid)
        let opening = subtract(plan.spendable, spentSoFar)
        let firstShortfall = reliable && plan.contains(now) && hasAnyPayment &&
            trackedDays >= minimumTrackedDays
            ? PlanLiquidity.firstShortfall(opening: opening, pace: pace, today: today,
                end: plan.end, dueByDay: dueByDay, calendar: calendar) : nil
        return PaydayForecast(
            projectedLeft: closing,
            everydayPace: pace,
            trackedDays: hasAnyPayment ? trackedDays : 0,
            afterBills: afterBills,
            monthEndLeft: reliable ? monthEndLeft : nil,
            isReliable: reliable,
            firstShortfallDay: firstShortfall
        )
    }
}


/// Find the first negative end-of-day plan balance before payday. No future
/// income is assumed. Jump between bill dates; never iterate unbounded days.
enum PlanLiquidity {
    static func firstShortfall(opening: Int, pace: Int, today: Date, end: Date,
                               dueByDay: [Date: Int], calendar: Calendar) -> Date? {
        guard pace >= 0, today < end, dueByDay.values.allSatisfy({ $0 >= 0 }) else { return nil }
        var balance = Decimal(opening)
        var day = today
        balance -= Decimal(dueByDay[today, default: 0])
        if balance < 0 { return today }
        let finalDay = calendar.startOfDay(for: end)
        // Payday itself belongs to the next plan.
        for next in dueByDay.keys.filter({ $0 > today && $0 < finalDay }).sorted() + [finalDay] {
            guard let distance = calendar.dateComponents([.day], from: day, to: next).day,
                  distance > 0 else { return nil }
            if pace > 0 {
                let beforeEvent = distance - 1
                if Decimal(pace) * Decimal(beforeEvent) > balance {
                    var quotient = balance / Decimal(pace)
                    var whole = Decimal.zero
                    NSDecimalRound(&whole, &quotient, 0, .down)
                    let offset = NSDecimalNumber(decimal: whole).intValue + 1
                    return calendar.date(byAdding: .day, value: offset, to: day)
                }
            }
            if next == finalDay { return nil }
            balance -= Decimal(pace) * Decimal(distance)
            balance -= Decimal(dueByDay[next, default: 0])
            if balance < 0 { return next }
            day = next
        }
        return nil
    }
}


/// A distinct scenario, not the plan's payday baseline or a predicted bank
/// balance. Start with currently spendable cash, carry forward the observed
/// everyday pace, and reserve scheduled obligations. Expected income is shown
/// in a separate optimistic scenario and never posted to the ledger.
struct CashFlowScenario: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        let day: Date
        let withoutIncome: Int
        let withExpectedIncome: Int?
    }
    let opening: Int
    let everydayPace: Int
    let scheduledOutflow: Int
    let expectedIncome: Int?
    let points: [Point]
    let firstShortfall: Date?
    let firstShortfallWithIncome: Date?
    let usesCurrencyConversion: Bool

    var closing: Point? { points.last }

    /// Bounded read-only forecast. Today's already-recorded transactions are
    /// included in opening; unpaid obligations today or earlier are immediate.
    /// Upcoming scheduled income is not cash and overdue income is not assumed.
    static func compute(opening: Int, pace: Int, bills: [Bill], incomes: [RecurringIncome],
                        cards: [Card], currency: String, today: Date, days: Int,
                        calendar: Calendar, rates: RateTable?, openingUsesConversion: Bool) -> Self? {
        guard (1...90).contains(days), pace >= 0, today.timeIntervalSinceReferenceDate.isFinite,
              let end = calendar.date(byAdding: .day, value: days + 1, to: today) else { return nil }
        var usesConversion = openingUsesConversion
        func units(_ amount: Money) -> Int? {
            guard amount.minorUnits > 0 else { return nil }
            if amount.currencyCode == currency { return amount.minorUnits }
            usesConversion = true
            guard let value = rates?.convert(amount, to: currency), value.minorUnits > 0 else { return nil }
            return value.minorUnits
        }
        func add(_ lhs: Int, _ rhs: Int) -> Int? {
            let result = lhs.addingReportingOverflow(rhs)
            return result.overflow ? nil : result.partialValue
        }

        // Do not generate future obligations from stopped series. For open
        // series, keep existing unpaid and overdue occurrences and require
        // materialization to reach the forecast horizon.
        // Closed series retain unpaid historical obligations; only generation
        // stops. Prospective edits can also leave a real upcoming obligation.
        guard bills.allSatisfy({ $0.dueDate.timeIntervalSinceReferenceDate.isFinite &&
            ($0.paidOn?.timeIntervalSinceReferenceDate.isFinite ?? true) }) else { return nil }
        let scheduled = CycleRoller.materialize(bills, before: end, calendar: calendar)
        let series = Dictionary(grouping: scheduled, by: \.recurringID)
        guard series.values.allSatisfy({ records in
            (records.contains(where: { $0.seriesClosed == true }) ||
                records.contains(where: { $0.dueDate >= end })) &&
                Set(records.map { calendar.startOfDay(for: $0.dueDate) }).count == records.count
        }) else { return nil }
        var debits: [Date: Int] = [:]
        var totalOutflow = 0
        for bill in scheduled where !bill.isPaid && bill.dueDate < end {
            guard let value = units(bill.amount),
                  let next = add(totalOutflow, value) else { return nil }
            let day = max(today, calendar.startOfDay(for: bill.dueDate))
            guard let daily = add(debits[day, default: 0], value) else { return nil }
            totalOutflow = next
            debits[day] = daily
        }

        // Only future occurrences expected on active, spendable accounts.
        // Overdue schedules are not rolled forward or presumed paid.
        let eligible = cards.filter { $0.isActive && $0.isSpendable }
        guard Set(eligible.map(\.id)).count == eligible.count else { return nil }
        let spendable = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0.currencyCode) })
        var credits: [Date: Int] = [:]
        var totalIncome: Int? = 0
        for income in incomes where income.isActive && spendable[income.cardID] != nil {
            guard income.nextExpectedDate.timeIntervalSinceReferenceDate.isFinite else { totalIncome = nil; break }
            let first = calendar.startOfDay(for: income.nextExpectedDate)
            guard first > today, first < end else { continue }
            guard spendable[income.cardID] == income.amount.currencyCode,
                  let value = units(income.amount) else { totalIncome = nil; break }
            var nextDate = income.nextExpectedDate
            for _ in 0..<91 {
                let day = calendar.startOfDay(for: nextDate)
                if day >= end { break }
                guard let previous = totalIncome, let sum = add(previous, value),
                      let daily = add(credits[day, default: 0], value) else { totalIncome = nil; break }
                totalIncome = sum
                credits[day] = daily
                let next = income.nextDate(after: nextDate, calendar: calendar)
                guard next.timeIntervalSinceReferenceDate.isFinite,
                      calendar.startOfDay(for: next) > day else { totalIncome = nil; break }
                nextDate = next
            }
            if totalIncome == nil { break }
        }

        var baseline = opening
        var optimistic: Int? = totalIncome == nil ? nil : opening
        var points: [Point] = []
        var shortfall: Date?, optimisticShortfall: Date?
        for offset in 0...days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  let afterPace = add(baseline, offset == 0 ? 0 : -pace),
                  let afterBills = add(afterPace, -debits[day, default: 0]) else { return nil }
            baseline = afterBills
            if baseline < 0 && shortfall == nil { shortfall = day }
            if let old = optimistic {
                if let paid = add(old, offset == 0 ? 0 : -pace),
                   let after = add(paid, -debits[day, default: 0]),
                   let received = add(after, credits[day, default: 0]) {
                    optimistic = received
                    if received < 0 && optimisticShortfall == nil { optimisticShortfall = day }
                } else {
                    optimistic = nil
                    totalIncome = nil
                }
            }
            points.append(Point(day: day, withoutIncome: baseline, withExpectedIncome: optimistic))
        }
        if totalIncome == nil {
            points = points.map { Point(day: $0.day, withoutIncome: $0.withoutIncome, withExpectedIncome: nil) }
            optimisticShortfall = nil
        }
        return Self(opening: opening, everydayPace: pace, scheduledOutflow: totalOutflow,
                    expectedIncome: totalIncome, points: points, firstShortfall: shortfall,
                    firstShortfallWithIncome: optimisticShortfall, usesCurrencyConversion: usesConversion)
    }
}
