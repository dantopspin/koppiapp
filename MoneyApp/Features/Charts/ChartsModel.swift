import Foundation

/// Chart data derived from the store's payments for the current period.
@MainActor
struct ChartsModel {
    struct Slice: Identifiable, Hashable {
        let category: SpendCategory
        let total: Int
        var id: SpendCategory { category }
    }

    /// Preserve the old icon tie-break, then use stable wire identity for
    /// custom categories sharing the same icon. Dictionary order is undefined.
    static func orderedSlices(_ slices: [Slice]) -> [Slice] {
        slices.sorted {
            if $0.total != $1.total { return $0.total > $1.total }
            if $0.category.systemImage != $1.category.systemImage {
                return $0.category.systemImage < $1.category.systemImage
            }
            return $0.category.rawValue < $1.category.rawValue
        }
    }

    /// Shared by both chart modes and the legend; use Double to avoid integer overflow.
    static func categoryShare(_ slice: Slice, in slices: [Slice]) -> Double {
        categoryShare(slice, total: slices.reduce(0.0) { $0 + Double($1.total) })
    }

    /// Presentation only. Compute the denominator once per breakdown, not
    /// once per legend entry and again for its bar geometry.
    static func categoryShare(_ slice: Slice, total: Double) -> Double {
        total > 0 ? Double(slice.total) / total : 0
    }

    static func validSelection(_ selection: SpendCategory?, in slices: [Slice]) -> SpendCategory? {
        guard let selection, slices.contains(where: { $0.category == selection }) else { return nil }
        return selection
    }

    struct DayTotal: Identifiable, Hashable {
        let day: Date
        let total: Int
        var id: Date { day }
    }

    let categorySlices: [Slice]
    let dailyTotals: [DayTotal]
    let trackedDays: Int
    let paymentCount: Int
    /// Everyday spending ÷ days actually tracked (never calendar days).
    let dailyAverage: Int
    let biggestPayment: Payment?

    /// The period being shown. Offset 0 is the current plan period, −1 the one before.
    let interval: DateInterval
    let offset: Int
    let calendar: Calendar
    let comparisonChange: Double?
    let customRange: HistoryDateRange?
    let usesCalendarPeriods: Bool
    let cycleLimit: Int?
    let now: Date
    let utilization: CycleUtilization?
    let unvaluedCount: Int
    let hasOverflowedTotals: Bool
    let paceRemaining: Int?

    struct CycleUtilization: Equatable {
        let spent: Int
        let reserved: Int
        let remaining: Int
        let overBy: Int

        init?(limit: Int?, spent: Int, reserved: Int) {
            guard let limit, limit > 0 else { return nil }
            self.spent = max(0, spent)
            self.reserved = max(0, reserved)
            let free = limit.subtractingClamped(self.spent).subtractingClamped(self.reserved)
            remaining = max(0, free)
            overBy = max(0, 0.subtractingClamped(free))
        }
    }

    static func pace(limit: Int, reserved: Int, dailyAverage: Int, days: Int, paidBills: Int = 0) -> Int {
        let (product, overflow) = max(0, dailyAverage).multipliedReportingOverflow(by: max(0, days))
        return limit.subtractingClamped(reserved).subtractingClamped(paidBills).subtractingClamped(overflow ? Int.max : product)
    }

    init(store: MoneyStore, offset: Int = 0, customRange: HistoryDateRange? = nil) {
        let calendar = store.calendar
        let tracking = !store.hasActivatedBudget
        let interval = customRange.map { Self.interval(for: $0, calendar: calendar) }
            ?? (tracking
                ? Self.monthInterval(offset: offset, now: store.now, calendar: calendar)
                : Self.interval(offset: offset, plan: store.plan, calendar: calendar))
        self.interval = interval
        self.offset = offset
        self.calendar = calendar
        self.customRange = customRange
        self.usesCalendarPeriods = tracking
        self.now = store.now
        if customRange != nil || tracking {
            cycleLimit = nil
        } else if offset == 0 {
            cycleLimit = store.plan.limit.minorUnits
        } else if offset < 0 {
            cycleLimit = store.archivedCycles.last {
                $0.start == interval.start && $0.end == interval.end && $0.limit.currencyCode == store.currencyCode
            }?.limit.minorUnits
        } else {
            cycleLimit = nil
        }

        let previousInterval: DateInterval? = customRange == nil
            ? (tracking
                ? Self.monthInterval(offset: offset - 1, now: store.now, calendar: calendar)
                : Self.interval(offset: offset - 1, plan: store.plan, calendar: calendar))
            : nil
        let today = calendar.startOfDay(for: store.now)
        let todayEnd = calendar.date(byAdding: .day, value: 1, to: today) ?? store.now

        // Precompute fair-comparison boundaries so we collect current, previous,
        // and fair-comparison stats in a single O(N) pass over `store.payments`.
        let comparisonBounds: (currentEnd: Date, previousEnd: Date)? = previousInterval.flatMap { previous in
            let elapsed = calendar.dateComponents([.day], from: interval.start, to: min(interval.end, todayEnd)).day ?? 0
            let previousDays = calendar.dateComponents([.day], from: previous.start, to: previous.end).day ?? 0
            let days = min(elapsed, previousDays)
            guard days >= PaydayForecast.minimumTrackedDays,
                  let currentEnd = calendar.date(byAdding: .day, value: days, to: interval.start),
                  let previousEnd = calendar.date(byAdding: .day, value: days, to: previous.start) else { return nil }
            return (currentEnd, previousEnd)
        }

        var categoryTotals: [SpendCategory: Int] = [:]
        var everydayByDay: [Date: Int] = [:]
        var lastDay: DateInterval?
        var firstInPeriodDate: Date?
        var inPeriodCount = 0
        var everydaySum = 0
        var spendingSum = 0
        var missingSpending = 0
        var overflowedSpending = false
        var previousReliable = true
        var fairCurrentReliable = true
        var fairPreviousReliable = true
        func accumulate(_ amount: Int, into total: inout Int, reliable: inout Bool) {
            let sum = total.addingReportingOverflow(amount)
            if sum.overflow { reliable = false }
            else { total = sum.partialValue }
        }
        var maxSpending: Payment?
        var previousSpentSum = 0
        var fairCurrentCount = 0
        var fairCurrentSpent = 0
        var fairPreviousCount = 0
        var fairPreviousSpent = 0

        for payment in store.payments {
            let date = payment.date
            if date >= interval.start && date < interval.end && date < todayEnd {
                inPeriodCount += 1
                if let first = firstInPeriodDate {
                    if date < first { firstInPeriodDate = date }
                } else {
                    firstInPeriodDate = date
                }
                if payment.isSpending, let units = EverydayInsights.frozenValue(payment, currency: store.currencyCode), units >= 0 {
                    let sum = spendingSum.addingReportingOverflow(units)
                    if sum.overflow { overflowedSpending = true }
                    else { spendingSum = sum.partialValue }
                    for portion in payment.categoryUnits(total: units) {
                        categoryTotals[portion.category, default: 0] = categoryTotals[portion.category, default: 0].addingClamped(portion.minorUnits)
                    }
                    if let currentMax = maxSpending {
                        let currentMaxUnits = EverydayInsights.frozenValue(currentMax, currency: store.currencyCode) ?? 0
                        if units > currentMaxUnits || (units == currentMaxUnits && payment.id.uuidString < currentMax.id.uuidString) {
                            maxSpending = payment
                        }
                    } else {
                        maxSpending = payment
                    }
                    if payment.isEveryday {
                        everydaySum = everydaySum.addingClamped(units)
                        let dayStart: Date
                        if let cached = lastDay, date >= cached.start && date < cached.end {
                            dayStart = cached.start
                        } else {
                            dayStart = calendar.startOfDay(for: date)
                            if let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) {
                                lastDay = DateInterval(start: dayStart, end: nextDay)
                            }
                        }
                        everydayByDay[dayStart, default: 0] = everydayByDay[dayStart, default: 0].addingClamped(units)
                    }
                } else if payment.isSpending {
                    missingSpending += 1
                }
                if let bounds = comparisonBounds, date < bounds.currentEnd {
                    fairCurrentCount += 1
                    if payment.isSpending {
                        if let units = EverydayInsights.frozenValue(payment, currency: store.currencyCode), units >= 0 {
                            accumulate(units, into: &fairCurrentSpent, reliable: &fairCurrentReliable)
                        } else { fairCurrentReliable = false }
                    }
                }
            }
            if let previous = previousInterval, date >= previous.start && date < previous.end && date < todayEnd {
                if payment.isSpending {
                    if let units = EverydayInsights.frozenValue(payment, currency: store.currencyCode), units >= 0 {
                        accumulate(units, into: &previousSpentSum, reliable: &previousReliable)
                    } else { previousReliable = false }
                }
                if let bounds = comparisonBounds, date < bounds.previousEnd {
                    fairPreviousCount += 1
                    if payment.isSpending {
                        if let units = EverydayInsights.frozenValue(payment, currency: store.currencyCode), units >= 0 {
                            accumulate(units, into: &fairPreviousSpent, reliable: &fairPreviousReliable)
                        } else { fairPreviousReliable = false }
                    }
                }
            }
        }

        categorySlices = Self.orderedSlices(categoryTotals
            .map { Slice(category: $0.key, total: $0.value) }
            .filter { $0.total > 0 })

        dailyTotals = everydayByDay
            .map { DayTotal(day: $0.key, total: $0.value) }
            .sorted { $0.day < $1.day }

        // Tracked days: from the later of period start and the first payment,
        // to the earlier of period end and today. Never calendar days.
        let lastDayBoundary = min(calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end, today)
        let tracked: Int
        if customRange != nil {
            // Explicit dates mean the selected elapsed calendar days, including zero-spend days.
            // Do not dilute an average with dates that have not happened yet.
            tracked = max(0, (calendar.dateComponents([.day], from: interval.start, to: lastDayBoundary).day ?? -1) + 1)
        } else if let first = firstInPeriodDate {
            let start = calendar.startOfDay(for: max(interval.start, first))
            tracked = max(1, (calendar.dateComponents([.day], from: start, to: lastDayBoundary).day ?? 0) + 1)
        } else {
            tracked = 0
        }
        paymentCount = inPeriodCount
        if !tracking && customRange == nil && offset == 0 && interval.start == store.plan.start && interval.end == store.plan.end {
            // The live cycle: the one payday forecast owns the pace, so Charts and the
            // purchase preview always show the same average and tracked days.
            let forecast = store.forecast
            trackedDays = forecast.trackedDays
            dailyAverage = forecast.everydayPace
        } else {
            trackedDays = tracked
            dailyAverage = tracked > 0 ? AllowanceCalculator.divideRounded(everydaySum, by: tracked) : 0
        }
        biggestPayment = maxSpending
        totalSpent = spendingSum
        let current = !tracking && customRange == nil && offset == 0
        let unpaid = current ? store.bills.filter { !$0.isPaid && $0.dueDate < store.plan.end } : []
        let reserved = current ? (store.plan.setAside ?? 0).addingClamped(unpaid.reduce(0) { $0.addingClamped($1.reservedUnits(in: store.currencyCode, rates: store.rates, unresolvedHold: max(0, store.plan.spendable))) }) : 0
        let missing = missingSpending + unpaid.count { $0.isValuationPending(planCurrency: store.currencyCode) && store.rates?.convert($0.amount, to: store.currencyCode) == nil }
        unvaluedCount = missing
        hasOverflowedTotals = overflowedSpending
        utilization = !tracking && missing == 0 && !overflowedSpending && (!current || store.forecast.isReliable)
            ? CycleUtilization(limit: cycleLimit, spent: spendingSum, reserved: reserved) : nil
        let elapsed = (calendar.dateComponents([.day], from: interval.start, to: today).day ?? -1) + 1
        if current, let limit = cycleLimit, limit > 0, elapsed >= 3, store.now >= interval.start, store.now < interval.end, trackedDays > 0, missing == 0, store.forecast.isReliable {
            paceRemaining = store.forecast.projectedLeft
        } else {
            paceRemaining = nil
        }
        if customRange != nil {
            // A custom range has no corresponding prior pay cycle.
            previousTotalSpent = nil
            comparisonChange = nil
        } else {
            previousTotalSpent = previousReliable && previousSpentSum > 0 ? previousSpentSum : nil
            if comparisonBounds != nil, fairCurrentReliable, fairPreviousReliable, !overflowedSpending,
               fairCurrentCount >= PaydayForecast.minimumPaymentsForInsights,
               fairPreviousCount >= PaydayForecast.minimumPaymentsForInsights,
               fairPreviousSpent > 0 {
                comparisonChange = (Double(fairCurrentSpent) - Double(fairPreviousSpent)) / Double(fairPreviousSpent)
            } else {
                comparisonChange = nil
            }
        }
    }

    let totalSpent: Int
    /// Spending in the period before, or `nil` when nothing was tracked then.
    let previousTotalSpent: Int?

    /// Compare equal elapsed windows, never a partial cycle against a full one.
    static func fairComparison(payments: [Payment], current: DateInterval, previous: DateInterval, now: Date, calendar: Calendar,
                               currency: String? = nil) -> Double? {
        let todayEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let elapsed = calendar.dateComponents([.day], from: current.start, to: min(current.end, todayEnd)).day ?? 0
        let previousDays = calendar.dateComponents([.day], from: previous.start, to: previous.end).day ?? 0
        let days = min(elapsed, previousDays)
        guard days >= PaydayForecast.minimumTrackedDays,
              let currentEnd = calendar.date(byAdding: .day, value: days, to: current.start),
              let previousEnd = calendar.date(byAdding: .day, value: days, to: previous.start) else { return nil }
        let currentPayments = payments.filter { $0.date >= current.start && $0.date < currentEnd && $0.date < todayEnd }
        let previousPayments = payments.filter { $0.date >= previous.start && $0.date < previousEnd && $0.date < todayEnd }
        guard currentPayments.count >= PaydayForecast.minimumPaymentsForInsights,
              previousPayments.count >= PaydayForecast.minimumPaymentsForInsights else { return nil }
        guard let code = currency ?? (currentPayments + previousPayments).first(where: \.isSpending)?.planAmount.currencyCode else { return nil }
        func total(_ rows: [Payment]) -> Int? {
            var sum = 0
            for row in rows where row.isSpending {
                guard let units = EverydayInsights.frozenValue(row, currency: code), units >= 0 else { return nil }
                let next = sum.addingReportingOverflow(units)
                guard !next.overflow else { return nil }
                sum = next.partialValue
            }
            return sum
        }
        guard let prior = total(previousPayments), prior > 0, let current = total(currentPayments) else { return nil }
        return (Double(current) - Double(prior)) / Double(prior)
    }

    /// History's inclusive calendar days become a half-open chart interval.
    static func interval(for range: HistoryDateRange, calendar: Calendar) -> DateInterval {
        let start = calendar.startOfDay(for: min(range.start, range.end))
        let last = calendar.startOfDay(for: max(range.start, range.end))
        let end = calendar.date(byAdding: .day, value: 1, to: last) ?? last
        return DateInterval(start: start, end: end)
    }

    var isCurrentCycle: Bool { !usesCalendarPeriods && customRange == nil && offset == 0 }
    var isCurrentPeriod: Bool { customRange == nil && offset == 0 }

    /// Tracking uses actual civil months, never the placeholder payday.
    static func monthInterval(offset: Int, now: Date, calendar: Calendar) -> DateInterval {
        let base = calendar.dateInterval(of: .month, for: now)
        let anchor = base?.start ?? calendar.startOfDay(for: now)
        let shifted = calendar.date(byAdding: .month, value: offset, to: anchor) ?? anchor
        return calendar.dateInterval(of: .month, for: shifted) ?? base ?? DateInterval(start: shifted, duration: 86400)
    }

    /// Calendar rhythm when known; otherwise retain the original fixed-length fallback.
    static func interval(offset: Int, plan: SpendingPlan, calendar: Calendar) -> DateInterval {
        let length = max(1, calendar.dateComponents([.day], from: calendar.startOfDay(for: plan.start), to: calendar.startOfDay(for: plan.end)).day ?? 30)
        if offset == 0 { return DateInterval(start: plan.start, end: plan.end) }
        if let rhythm = plan.rhythm, rhythm != .changes {
            func shifted(_ date: Date, by periods: Int) -> Date {
                switch rhythm {
                case .monthly: PayRhythm.monthlyBoundary(from: date, by: periods, anchorDay: plan.resolvedMonthlyAnchor(calendar: calendar), calendar: calendar)
                case .weekly: calendar.date(byAdding: .day, value: periods * 7, to: date) ?? date
                case .everyTwoWeeks: calendar.date(byAdding: .day, value: periods * 14, to: date) ?? date
                case .changes: date
                }
            }
            let anchor = offset < 0 ? plan.start : plan.end
            let startOffset = offset < 0 ? offset : offset - 1
            let start = shifted(anchor, by: startOffset)
            let end = shifted(anchor, by: startOffset + 1)
            if end > start { return DateInterval(start: start, end: end) }
        }
        let start = calendar.date(byAdding: .day, value: length * offset, to: plan.start) ?? plan.start
        let end = calendar.date(byAdding: .day, value: length, to: start) ?? plan.end
        return DateInterval(start: start, end: end)
    }

    var hasEnoughForInsights: Bool {
        trackedDays >= PaydayForecast.minimumTrackedDays && paymentCount >= PaydayForecast.minimumPaymentsForInsights
    }

    var biggestDay: DayTotal? {
        dailyTotals.max { $0.total < $1.total }
    }

    /// Share of everyday spending that happened on Saturday or Sunday.
    func weekendShare(calendar: Calendar) -> Double {
        let total = dailyTotals.reduce(0.0) { $0 + Double($1.total) }
        guard total > 0 else { return 0 }
        let weekend = dailyTotals.filter { calendar.isDateInWeekend($0.day) }.reduce(0.0) { $0 + Double($1.total) }
        return weekend / total
    }
}
