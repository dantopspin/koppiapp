import Foundation

/// Deterministic, on-device spending anomaly and pace detector.
/// - Reuses `EverydayInsights.frozenValue` so transfers and unresolved currency valuations are excluded.
/// - Enforces minimum historical sample thresholds to avoid noisy or misleading alerts.
/// - Deduplicates overlapping alerts per category (e.g. suppresses drift if a spike is already reported).
enum SpendingAnomalyDetector {
    enum Kind: String, Equatable, Sendable {
        case unsustainablePace
        case unusualExpense
        case categorySpike
        case categoryDrift
    }

    enum Severity: Int, Comparable, Equatable, Sendable {
        case info = 0
        case caution = 1
        case warning = 2

        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Insight: Identifiable, Equatable, Sendable {
        let id: String
        let kind: Kind
        let severity: Severity
        let systemImage: String
        let category: SpendCategory?
        let paymentID: Payment.ID?
        let primaryAmount: Int?
        let baselineAmount: Int?
        let percentChange: Int?
        let projectedShortfallDays: Int?
    }

    // Minimum sample thresholds
    static let minHistoryForUnusualExpense = 5
    static let minHistoryDaysForSpike = 60
    static let minCategoryCountForSpike = 3
    static let minHistoryDaysForDrift = 90
    static let minElapsedDaysForPace = 3
    static let minRemainingDaysForPace = 2

    static func detect(
        payments: [Payment],
        bills: [Bill],
        plan: SpendingPlan,
        allowance: DailyAllowance?,
        now: Date,
        calendar: Calendar,
        forecast: PaydayForecast? = nil
    ) -> [Insight] {
        let currency = plan.currencyCode
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now

        // Filter to valued non-transfer outgoing expenses only.
        struct ValuedExpense {
            let payment: Payment
            let units: Int
            let category: SpendCategory
        }
        let expenses: [ValuedExpense] = payments.flatMap { payment -> [ValuedExpense] in
            guard payment.kind == .moneyOut, payment.date < tomorrow,
                  let units = EverydayInsights.frozenValue(payment, currency: currency),
                  units > 0 else { return [] }
            return payment.categoryUnits(total: units).filter { $0.minorUnits > 0 }.map {
                ValuedExpense(payment: payment, units: $0.minorUnits, category: $0.category)
            }
        }
        guard !expenses.isEmpty else { return [] }

        let earliestDate = expenses.map(\.payment.date).min() ?? now
        var insights: [Insight] = []

        // 1. Reuse the authoritative baseline; never estimate a competing
        // shortfall date from the daily allowance or a different denominator.
        if let allowance, plan.activation != .trackingOnly {
            let baseline = forecast ?? PaydayForecast.compute(plan: plan, payments: payments,
                bills: bills, now: now, calendar: calendar)
            if let paceInsight = detectUnsustainablePace(forecast: baseline, plan: plan,
                allowance: allowance, now: now, calendar: calendar) {
                insights.append(paceInsight)
            }
        }

        // 2–4: Single O(N) pass to bucket 90-day non-bill expenses by category and
        // accumulate 30/60/90-day window totals for spike and drift detection.
        let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: tomorrow) ?? today
        let thirtyDaysAgo = calendar.date(byAdding: .day, value: -30, to: tomorrow) ?? today
        let sixtyDaysAgo = calendar.date(byAdding: .day, value: -60, to: tomorrow) ?? today
        let ninetyDaysAgo = calendar.date(byAdding: .day, value: -90, to: tomorrow) ?? today
        let minMinorFloor = minorUnitFloor(for: currency)

        struct WindowBucket {
            var sum: Int = 0
            var count: Int = 0
            var overflowed = false

            mutating func include(_ amount: Int) {
                let result = sum.addingReportingOverflow(amount)
                if result.overflow { overflowed = true }
                else if !overflowed { sum = result.partialValue }
                count += 1
            }
        }

        // A partial category total is not a measured comparison. A known
        // individual expense can still be compared with known earlier purchases.
        var incompleteRecentCategories = Set<SpendCategory>()
        var incompletePriorCategories = Set<SpendCategory>()
        for payment in payments where payment.kind == .moneyOut && payment.billID == nil &&
            payment.date >= ninetyDaysAgo && payment.date < tomorrow {
            guard EverydayInsights.frozenValue(payment, currency: currency) == nil else { continue }
            if payment.date >= sixtyDaysAgo {
                incompleteRecentCategories.formUnion(payment.allocatedCategories)
            } else {
                incompletePriorCategories.formUnion(payment.allocatedCategories)
            }
        }

        var recentExpenses: [ValuedExpense] = []
        var nonBill90ByCategory: [SpendCategory: [ValuedExpense]] = [:]
        var window3: [SpendCategory: WindowBucket] = [:] // last 30 days
        var window2: [SpendCategory: WindowBucket] = [:] // 30–60 days ago
        var window1: [SpendCategory: WindowBucket] = [:] // 60–90 days ago

        for item in expenses where item.payment.billID == nil {
            let date = item.payment.date
            guard date >= ninetyDaysAgo && date < tomorrow else { continue }
            let category = item.category
            nonBill90ByCategory[category, default: []].append(item)
            if date >= sevenDaysAgo {
                recentExpenses.append(item)
            }
            if date >= thirtyDaysAgo {
                var bucket = window3[category] ?? WindowBucket()
                bucket.include(item.units)
                window3[category] = bucket
            } else if date >= sixtyDaysAgo {
                var bucket = window2[category] ?? WindowBucket()
                bucket.include(item.units)
                window2[category] = bucket
            } else {
                var bucket = window1[category] ?? WindowBucket()
                bucket.include(item.units)
                window1[category] = bucket
            }
        }

        // 2. Unusual individual expense (recent 7 days vs 90-day category median)
        recentExpenses.sort {
            if $0.units != $1.units { return $0.units > $1.units }
            if $0.payment.date != $1.payment.date { return $0.payment.date > $1.payment.date }
            return $0.payment.id.uuidString < $1.payment.id.uuidString
        }
        var flaggedUnusualCategories = Set<SpendCategory>()
        for candidate in recentExpenses {
            let category = candidate.category
            guard !flaggedUnusualCategories.contains(category),
                  let categoryHistory = nonBill90ByCategory[category] else { continue }
            let baselineUnits = categoryHistory
                .filter { $0.payment.id != candidate.payment.id && $0.payment.date < candidate.payment.date }
                .map(\.units)
                .sorted()

            guard baselineUnits.count >= minHistoryForUnusualExpense else { continue }
            let median = baselineUnits[baselineUnits.count / 2]
            guard median > 0 else { continue }
            // Must be >= 2.2x median AND at least minMinorFloor above median to avoid noisy micro-spend alerts.
            if AnomalyArithmetic.meetsThreshold(candidate.units, baseline: median, numerator: 22, denominator: 10)
                && candidate.units - median >= minMinorFloor {
                let pct = AnomalyArithmetic.percentIncrease(candidate.units, baseline: median)
                insights.append(Insight(
                    id: candidate.payment.categoryAllocations == nil ? "unusual-\(candidate.payment.id.uuidString)" : "unusual-\(candidate.payment.id.uuidString)-\(category.rawValue)",
                    kind: .unusualExpense,
                    severity: .caution,
                    systemImage: "exclamationmark.triangle",
                    category: category,
                    paymentID: candidate.payment.id,
                    primaryAmount: candidate.units,
                    baselineAmount: median,
                    percentChange: pct,
                    projectedShortfallDays: nil
                ))
                flaggedUnusualCategories.insert(category)
                if flaggedUnusualCategories.count >= 2 { break }
            }
        }

        // 3. Category spending spike (last 30 days vs previous 30 days)
        var spikedCategories = Set<SpendCategory>()

        if earliestDate <= sixtyDaysAgo {
            var spikeCandidates: [(SpendCategory, Int, Int, Int)] = []
            for (category, curBucket) in window3 {
                guard !incompleteRecentCategories.contains(category), !curBucket.overflowed,
                      let prevBucket = window2[category], !prevBucket.overflowed,
                      prevBucket.count >= minCategoryCountForSpike else { continue }
                let curSum = curBucket.sum
                let prevSum = prevBucket.sum
                guard prevSum > 0 else { continue }
                if AnomalyArithmetic.meetsThreshold(curSum, baseline: prevSum, numerator: 3, denominator: 2),
                   curSum - prevSum >= minMinorFloor,
                   let pct = AnomalyArithmetic.percentIncrease(curSum, baseline: prevSum) {
                    spikeCandidates.append((category, curSum, prevSum, pct))
                }
            }
            for (category, curSum, prevSum, pct) in spikeCandidates.sorted(by: {
                let left = $0.1 - $0.2, right = $1.1 - $1.2
                return left == right ? $0.0.rawValue < $1.0.rawValue : left > right
            }).prefix(2) {
                spikedCategories.insert(category)
                insights.append(Insight(
                    id: "spike-\(category.rawValue)",
                    kind: .categorySpike,
                    severity: .caution,
                    systemImage: "arrow.up.right",
                    category: category,
                    paymentID: nil,
                    primaryAmount: curSum,
                    baselineAmount: prevSum,
                    percentChange: pct,
                    projectedShortfallDays: nil
                ))
            }
        }

        // 4. Category drift (3 consecutive 30-day windows rising monotonically >= 25%)
        if earliestDate <= ninetyDaysAgo {
            for category in window3.keys.sorted(by: { $0.rawValue < $1.rawValue }) where !spikedCategories.contains(category) {
                guard !incompleteRecentCategories.contains(category), !incompletePriorCategories.contains(category),
                      let b3 = window3[category], let b2 = window2[category], let b1 = window1[category],
                      !b1.overflowed, !b2.overflowed, !b3.overflowed,
                      b1.count > 0, b2.count > 0 else { continue }
                let s3 = b3.sum
                let s2 = b2.sum
                let s1 = b1.sum
                guard s1 > 0, s3 > s2, s2 > s1,
                      AnomalyArithmetic.meetsThreshold(s3, baseline: s1, numerator: 5, denominator: 4),
                      s3 - s1 >= minMinorFloor,
                      let pct = AnomalyArithmetic.percentIncrease(s3, baseline: s1) else { continue }
                insights.append(Insight(
                    id: "drift-\(category.rawValue)",
                    kind: .categoryDrift,
                    severity: .info,
                    systemImage: "chart.line.uptrend.xyaxis",
                    category: category,
                    paymentID: nil,
                    primaryAmount: s3,
                    baselineAmount: s1,
                    percentChange: pct,
                    projectedShortfallDays: nil
                ))
                break // At most one drift insight to avoid noise
            }
        }

        // Swift's stable sort preserves the deterministic amount-based order
        // within each severity, rather than ranking alerts by arbitrary IDs.
        return insights.sorted { $0.severity > $1.severity }
    }

    private static func detectUnsustainablePace(
        forecast: PaydayForecast,
        plan: SpendingPlan,
        allowance: DailyAllowance,
        now: Date,
        calendar: Calendar
    ) -> Insight? {
        guard plan.contains(now), !allowance.isEstimate, forecast.isReliable,
              forecast.trackedDays >= minElapsedDaysForPace,
              allowance.daysLeft >= minRemainingDaysForPace,
              forecast.projectedLeft < 0, forecast.everydayPace > 0 else { return nil }

        let pace = forecast.everydayPace
        let sustainableDaily = max(0, allowance.dailyAmount)
        guard sustainableDaily == 0 || AnomalyArithmetic.meetsThreshold(
            pace, baseline: sustainableDaily, numerator: 6, denominator: 5) else { return nil }
        // The forecast withholds a date during early observation. Do not invent
        // one in the recap. When available, use the same date shown on Today.
        let shortfallDays = forecast.firstShortfallDay.flatMap { day -> Int? in
            let days = calendar.dateComponents([.day], from: day,
                to: calendar.startOfDay(for: plan.end)).day ?? 0
            return days > 0 ? days : nil
        }
        return Insight(
            id: sustainableDaily == 0 ? "pace-exhausted" : "pace-warning",
            kind: .unsustainablePace,
            severity: .warning,
            systemImage: "gauge.with.needle",
            category: nil,
            paymentID: nil,
            primaryAmount: pace,
            baselineAmount: sustainableDaily,
            percentChange: AnomalyArithmetic.percentIncrease(pace, baseline: sustainableDaily),
            projectedShortfallDays: shortfallDays
        )
    }

    /// Meaningful minimum delta (10 major units) so micro-fluctuations never trigger alerts.
    private static func minorUnitFloor(for currencyCode: String) -> Int {
        let digits = CurrencyInfo.fractionDigits(for: currencyCode)
        var scale = 1
        for _ in 0..<digits { scale *= 10 }
        return 10 * scale
    }
}


/// Read-only insight arithmetic. Exact minor units remain authoritative; an
/// unrepresentable percentage is unavailable, not zero or a fabricated cap.
enum AnomalyArithmetic {
    static func meetsThreshold(_ amount: Int, baseline: Int, numerator: Int, denominator: Int) -> Bool {
        guard amount > baseline, baseline > 0, numerator > denominator, denominator > 0 else { return false }
        // Preserve the historical half-up minor-unit threshold without Double.
        var threshold = Decimal(baseline) * Decimal(numerator) / Decimal(denominator)
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &threshold, 0, .plain)
        return Decimal(amount) >= rounded
    }

    static func percentIncrease(_ amount: Int, baseline: Int) -> Int? {
        guard amount >= baseline, baseline > 0 else { return nil }
        var ratio = Decimal(amount - baseline) * 100 / Decimal(baseline)
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &ratio, 0, .plain)
        guard !rounded.isNaN, rounded >= 0, rounded <= Decimal(Int.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).intValue
    }

    static func shortfallDays(today: Int, daily: Int, pace: Int, days: Int) -> Int? {
        guard daily >= 0, pace > 0, days > 0 else { return nil }
        // At most two Int-sized factors: Decimal can represent the product.
        // Check full coverage before division, then convert only a bounded result.
        let pool = Decimal(max(0, today)) + Decimal(daily) * Decimal(days - 1)
        if pool >= Decimal(pace) * Decimal(days) { return 0 }
        var quotient = pool / Decimal(pace)
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &quotient, 0, .down)
        guard !rounded.isNaN, rounded >= 0, rounded < Decimal(days) else { return nil }
        return days - NSDecimalNumber(decimal: rounded).intValue
    }
}
