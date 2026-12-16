import Foundation

struct PlanHubSummary {
    let worth: NetWorth
    let usesForeignCurrency: Bool
    let activeGoals: Int
    let subscriptions: SubscriptionSummary
    let unpaidBills: Int
    let recurringCount: Int
    let openDebts: Int
    let limitCount: Int
}

struct PlanHubCacheKey: Equatable {
    let cardsRevision: Int
    let paymentsRevision: Int
    let billsRevision: Int
    let planRevision: Int
    let ratesRevision: Int
    let clockRevision: Int
    let goalsRevision: Int
    let debtsRevision: Int
    let thingsRevision: Int
    let incomesRevision: Int
}

extension MoneyStore {
    var planHubSummary: PlanHubSummary {
        // Register observable dependencies even on cache hits.
        let (cards, payments, bills, plan, rates, now, calendar) =
            (self.cards, self.payments, self.bills, self.plan, self.rates, self.now, self.calendar)
        let (goals, debts, things, incomes) = (savingsGoals, self.debts, self.things, recurringIncomes)
        _ = (payments, bills, rates, now, calendar, incomes)
        let key = PlanHubCacheKey(
            cardsRevision: cardsRevision,
            paymentsRevision: paymentsRevision,
            billsRevision: billsRevision,
            planRevision: planRevision,
            ratesRevision: ratesRevision,
            clockRevision: clockRevision,
            goalsRevision: goalsRevision,
            debtsRevision: debtsRevision,
            thingsRevision: thingsRevision,
            incomesRevision: incomesRevision
        )
        if let cached = planHubCache, cached.key == key {
            return cached.value
        }
        let value = PlanHubSummary(
            worth: netWorth,
            usesForeignCurrency: cards.contains { $0.currencyCode != currencyCode }
                || things.contains { $0.value.currencyCode != currencyCode }
                || debts.contains { $0.isOpen && $0.amount.currencyCode != currencyCode },
            activeGoals: goals.filter { goal in
                guard let card = goalAccount(goal), card.isActive,
                      let cardBalance = availableBalance(of: card) else { return false }
                return goal.progress(balance: cardBalance) != nil && !goal.isComplete(balance: cardBalance)
            }.count,
            subscriptions: subscriptionsModel.summary,
            unpaidBills: billsThisPeriod.filter { !$0.isPaid && $0.seriesClosed != true }.count,
            recurringCount: activeRecurringIncomes.count,
            openDebts: debts.filter(\.isOpen).count,
            limitCount: plan.categoryLimits.count
        )
        planHubCache = (key, value)
        return value
    }

    @discardableResult
    func saveHubCategoryLimit(_ category: SpendCategory, amount: Int) -> Bool {
        guard !isWriteBlocked, amount >= 0, categories(isIncome: false).contains(category) else { return false }
        let previous = plan
        let previousBills = bills
        plan.categoryLimits[category] = amount == 0 ? nil : amount
        if writer == nil { persist(); return true }
        do { try commitDurably(); return true }
        catch { plan = previous; bills = previousBills; return false }
    }
}
