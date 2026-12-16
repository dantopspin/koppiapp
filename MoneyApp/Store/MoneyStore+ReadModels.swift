import Foundation

// MARK: - Financial Recaps Read Model

struct FinancialRecapCacheKey: Equatable {
    let weekly: Bool
    let paymentsRevision: Int
    let planRevision: Int
    let clockRevision: Int
}

struct FinancialRecapTotalsModel: Equatable {
    let previousStart: Date
    let current: EverydayInsights.Totals
    let previous: EverydayInsights.Totals
    let topCategory: SpendCategory?
    let topCategoryTotal: Int
    var pattern: EverydayInsights.DailyPattern? = nil
}

// MARK: - Subscriptions Read Model

struct SubscriptionsCacheKey: Equatable {
    let billsRevision: Int
    let planRevision: Int
    let ratesRevision: Int
    let clockRevision: Int
}

struct SubscriptionsReadModel {
    let summary: SubscriptionSummary
    let priceChanges: [UUID: SubscriptionPriceChange.Change]
    let nextEditableDueByID: [Bill.ID: Date]
}

// MARK: - Savings Goals Read Model

struct SavingsGoalsCacheKey: Equatable {
    let goalsRevision: Int
    let cardsRevision: Int
    let paymentsRevision: Int
    let clockRevision: Int
}

struct SavingsGoalRowReadModel: Identifiable, Equatable {
    let id: SavingsGoal.ID
    let goal: SavingsGoal
    let account: Card?
    let balance: Money?
    let progress: Double?
    let isComplete: Bool
    let requiredMonthly: Money?
    let estimatedCompletion: Date?
    let canMove: Bool
}

struct SavingsGoalsReadModel: Equatable {
    let rows: [SavingsGoalRowReadModel]
    let hasAvailableAccounts: Bool
}

// MARK: - Upcoming Bills Calendar Read Model

struct UpcomingBillsMonthCacheKey: Equatable {
    let monthOffset: Int
    let billsRevision: Int
    let clockRevision: Int
}

struct UpcomingBillsMonthReadModel {
    let monthOffset: Int
    let monthIntervals: [DateInterval?]
    let days: [UpcomingBillsCalendar.Day]
    let overdue: [UpcomingBillsCalendar.Day]
}

extension MoneyStore {
    /// Cached current & previous period recap totals for `FinancialRecapsView`.
    /// Keyed only on `(weekly, paymentsRevision, planRevision, clockRevision)` so FX
    /// refreshes or unrelated mutations never rescan payments.
    func financialRecapTotals(weekly: Bool) -> FinancialRecapTotalsModel {
        let (payments, plan, now, calendar) = (self.payments, self.plan, self.now, self.calendar)
        let key = FinancialRecapCacheKey(
            weekly: weekly,
            paymentsRevision: paymentsRevision,
            planRevision: planRevision,
            clockRevision: clockRevision
        )
        if let cached = financialRecapCache, cached.key == key {
            return cached.value
        }
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let start = calendar.date(byAdding: .day, value: weekly ? -7 : -30, to: end) ?? end
        let previousStart = calendar.date(byAdding: .day, value: weekly ? -7 : -30, to: start) ?? start
        let currency = plan.currencyCode
        var daily: [Date: Int] = [:]
        var current = EverydayInsights.Totals()
        var previous = EverydayInsights.Totals()
        for payment in payments where payment.date >= previousStart && payment.date < end {
            if payment.date >= start {
                current.include(payment, currency: currency)
                if !weekly, payment.isEveryday, let amount = EverydayInsights.frozenValue(payment, currency: currency) {
                    let day = calendar.startOfDay(for: payment.date)
                    daily[day] = daily[day, default: 0].addingClamped(amount)
                }
            }
            else { previous.include(payment, currency: currency) }
        }
        let top = current.categories.max { a, b in
            a.value == b.value ? a.key.rawValue < b.key.rawValue : a.value < b.value
        }
        let model = FinancialRecapTotalsModel(
            previousStart: previousStart,
            current: current,
            previous: previous,
            topCategory: top?.key,
            topCategoryTotal: top?.value ?? 0,
            pattern: current.isComplete ? EverydayInsights.pattern(daily: daily, end: end, calendar: calendar) : nil
        )
        financialRecapCache = (key, model)
        return model
    }

    /// Cached subscription summary, renewal price-change comparisons, and next editable dates.
    var subscriptionsModel: SubscriptionsReadModel {
        let (bills, plan, rates, now, calendar) = (self.bills, self.plan, self.rates, self.now, self.calendar)
        let key = SubscriptionsCacheKey(
            billsRevision: billsRevision,
            planRevision: planRevision,
            ratesRevision: ratesRevision,
            clockRevision: clockRevision
        )
        if let cached = subscriptionsModelCache, cached.key == key {
            return cached.value
        }
        let today = calendar.startOfDay(for: now)
        let summary = SubscriptionSummary(
            bills: bills,
            today: today,
            currencyCode: plan.currencyCode,
            rates: rates,
            calendar: calendar
        )
        let priceChanges = SubscriptionPriceChange.changes(for: summary.active, history: bills)
        var nextDue: [Bill.ID: Date] = [:]
        nextDue.reserveCapacity(summary.active.count)
        for bill in summary.active {
            nextDue[bill.id] = nextEditableDue(for: bill)
        }
        let model = SubscriptionsReadModel(
            summary: summary,
            priceChanges: priceChanges,
            nextEditableDueByID: nextDue
        )
        subscriptionsModelCache = (key, model)
        return model
    }

    /// Cached savings goal progress, 90-day contribution history, and completion forecasts.
    /// Keyed only on `(goalsRevision, cardsRevision, paymentsRevision, clockRevision)`.
    var savingsGoalsModel: SavingsGoalsReadModel {
        let (goals, cards, payments, now, calendar) = (self.savingsGoals, self.cards, self.payments, self.now, self.calendar)
        let key = SavingsGoalsCacheKey(
            goalsRevision: goalsRevision,
            cardsRevision: cardsRevision,
            paymentsRevision: paymentsRevision,
            clockRevision: clockRevision
        )
        if let cached = savingsGoalsModelCache, cached.key == key {
            return cached.value
        }
        let today = calendar.startOfDay(for: now)
        let spendableCurrencies = Set(cards.filter { $0.isActive && $0.isSpendable && self.availableBalance(of: $0) != nil }.map(\.currencyCode))
        var rows: [SavingsGoalRowReadModel] = []
        rows.reserveCapacity(goals.count)
        for goal in goals {
            let account = goalAccount(goal)
            let balance = account.flatMap { self.availableBalance(of: $0) }
            let progress = balance.flatMap { goal.progress(balance: $0) }
            let isComplete = balance.map { goal.isComplete(balance: $0) } ?? false
            let requiredMonthly: Money?
            let estimatedCompletion: Date?
            if let account, let balance, progress != nil, !isComplete {
                requiredMonthly = goal.deadline.flatMap { deadline in
                    SavingsGoalForecast.requiredMonthlyContribution(
                        target: goal.target,
                        balance: balance,
                        today: today,
                        deadline: deadline,
                        calendar: calendar
                    )
                }
                if let net = SavingsGoalForecast.recentContributions(card: account, payments: payments, today: today, calendar: calendar) {
                    estimatedCompletion = SavingsGoalForecast.completionDate(
                        target: goal.target,
                        balance: balance,
                        netContributions: net,
                        observedDays: 90,
                        today: today,
                        calendar: calendar
                    )
                } else {
                    estimatedCompletion = nil
                }
            } else {
                requiredMonthly = nil
                estimatedCompletion = nil
            }
            let canMove = balance != nil && (account.map { spendableCurrencies.contains($0.currencyCode) } ?? false)
            rows.append(SavingsGoalRowReadModel(
                id: goal.id,
                goal: goal,
                account: account,
                balance: balance,
                progress: progress,
                isComplete: isComplete,
                requiredMonthly: requiredMonthly,
                estimatedCompletion: estimatedCompletion,
                canMove: canMove
            ))
        }
        let model = SavingsGoalsReadModel(
            rows: rows,
            hasAvailableAccounts: !availableGoalAccounts().isEmpty
        )
        savingsGoalsModelCache = (key, model)
        return model
    }

    /// Cached projected monthly obligations for `UpcomingBillsCalendarView`.
    /// Keyed only on `(monthOffset, billsRevision, clockRevision)`.
    func upcomingBillsMonthModel(monthOffset: Int) -> UpcomingBillsMonthReadModel {
        let (bills, now, calendar) = (self.bills, self.now, self.calendar)
        let key = UpcomingBillsMonthCacheKey(
            monthOffset: monthOffset,
            billsRevision: billsRevision,
            clockRevision: clockRevision
        )
        if let cached = upcomingBillsMonthCache, cached.key == key {
            return cached.value
        }
        let today = calendar.startOfDay(for: now)
        let monthIntervals = (0..<12).map { UpcomingBillsCalendar.month(offset: $0, today: today, calendar: calendar) }
        let selectedMonth = (0..<12).contains(monthOffset)
            ? monthIntervals[monthOffset]
            : UpcomingBillsCalendar.month(offset: monthOffset, today: today, calendar: calendar)
        let days = selectedMonth.map {
            UpcomingBillsCalendar.days(bills: bills, month: $0, today: today, calendar: calendar)
        } ?? []
        let overdue = monthOffset == 0
            ? UpcomingBillsCalendar.overdue(bills: bills, today: today, calendar: calendar)
            : []
        let model = UpcomingBillsMonthReadModel(
            monthOffset: monthOffset,
            monthIntervals: monthIntervals,
            days: days,
            overdue: overdue
        )
        upcomingBillsMonthCache = (key, model)
        return model
    }
}
