import Foundation

/// Changing the main currency.
///
/// Every amount keeps the currency it was entered in and is never rewritten.
/// Only what is stored *in the main currency* is re-valued: the plan, each
/// payment's frozen value, bills' estimates and card balance corrections.
/// Closed cycles and net-worth history stay as they were recorded.
extension MoneyStore {
    /// The main currency starts as the phone's region, which is often not the
    /// money someone holds. On a ledger with nothing but cards, take theirs.
    /// Anything already recorded in the old currency blocks the change.
    func adoptCardCurrency() {
        guard !isWriteBlocked, !sharing.isActive, plan.activation == nil,
              payments.isEmpty, bills.isEmpty, debts.isEmpty, savingsGoals.isEmpty,
              plan.categoryLimits.isEmpty, recurringIncomes.isEmpty,
              let code = activeCards.first(where: \.isSpendable)?.currencyCode,
              code != currencyCode else { return }
        var next = plan
        next.limit = .zero(code)
        next.cycleOpeningCash = 0
        next.setAside = nil
        next.pendingPaydayIncome = nil
        plan = next
        refreshOpeningCash()
        persist()
    }

    /// Past payments in another currency wait for their day's rate. Fill them in, a batch at a
    /// time, until none are left or two batches in a row bring nothing (offline, rate missing).
    /// Safe to call often: it does nothing when no payment is waiting.
    func recoverPendingHistory() async {
        var misses = 0
        for _ in 0..<12 {
            guard pendingHistoricalConversionCount > 0, !Task.isCancelled else { return }
            let filled = await recoverHistoricalConversions()
            misses = filled == 0 ? misses + 1 : 0
            if misses >= 2 { return }
        }
    }

    /// Why the main currency can't be changed right now.
    enum MainCurrencyBlock: Equatable, Sendable {
        case sameCurrency
        case writeBlocked
        /// A shared plan has one currency for everyone in it.
        case sharedPlan
        /// No usable rate to the new currency yet. Never guess one.
        case noRates
    }

    /// What a switch would do, shown before the person confirms.
    struct MainCurrencyPreview: Equatable, Identifiable, Sendable {
        var id: String { to }
        let from: String
        let to: String
        /// Units of `to` for 1 unit of `from`, today.
        let rate: Decimal
        let currentBudget: Money
        /// The budget converted at today's rate. The saved budget is re-derived
        /// from the ledger, so it can differ slightly.
        let convertedBudget: Money
    }

    func mainCurrencyBlock(for code: String) -> MainCurrencyBlock? {
        if code == currencyCode { return .sameCurrency }
        if isWriteBlocked { return .writeBlocked }
        if sharing.isActive { return .sharedPlan }
        guard let rates, rates.isValid(at: now),
              rates.rate(from: currencyCode, to: code) != nil else { return .noRates }
        return nil
    }

    func mainCurrencyPreview(to code: String) -> MainCurrencyPreview? {
        guard mainCurrencyBlock(for: code) == nil, let rates,
              let rate = rates.rate(from: currencyCode, to: code),
              let budget = rates.convert(plan.limit, to: code) else { return nil }
        return MainCurrencyPreview(from: currencyCode, to: code, rate: rate,
                                   currentBudget: plan.limit, convertedBudget: budget)
    }

    /// Switches the main currency, all or nothing. Returns the new budget, or
    /// `nil` when nothing was changed.
    @discardableResult
    func changeMainCurrency(to code: String) -> Money? {
        guard mainCurrencyBlock(for: code) == nil, let rates else { return nil }
        let old = currencyCode
        let prior = snapshot

        func units(_ value: Int) -> Int? {
            rates.convert(Money(minorUnits: value, currencyCode: old), to: code)?.minorUnits
        }

        // 1. The plan first: everything below reads the main currency from it.
        guard let limit = rates.convert(plan.limit, to: code) else { return nil }
        var next = plan
        next.limit = limit
        var categoryLimits: [SpendCategory: Int] = [:]
        for (category, value) in plan.categoryLimits {
            guard let converted = units(value) else { return nil }
            categoryLimits[category] = converted
        }
        next.categoryLimits = categoryLimits
        if let setAside = plan.setAside {
            guard let converted = units(setAside) else { return nil }
            next.setAside = converted
        }
        if let opening = plan.cycleOpeningCash {
            guard let converted = units(opening) else { return nil }
            next.cycleOpeningCash = converted
        }
        if let income = plan.pendingPaydayIncome, income.currencyCode == old {
            guard let converted = rates.convert(income, to: code) else { return nil }
            next.pendingPaydayIncome = converted
        }
        plan = next

        // 2. Payments: drop the old frozen rate and value each one again.
        //    Past days use that day's rate; a day with no rate yet waits, and
        //    is never filled with today's rate.
        let cache = ExchangeRateService.loadHistoricalCache()
        for index in payments.indices {
            var payment = payments[index]
            payment.planRate = nil
            payment.historicalFX = nil
            payment.historicalFXPending = nil
            payment.destinationPlanRate = nil
            payment.destinationPlanAmount = nil
            if payment.kind == .move {
                if let valued = valuedTransfer(payment, previous: nil) {
                    payments[index] = valued
                } else {
                    payment.planAmount = .zero(code)
                    payments[index] = payment
                }
            } else {
                payments[index] = withPlanAmount(payment, historicalCache: cache)
            }
        }

        // 3. Bills: their estimates were in the old currency.
        for index in bills.indices { bills[index].planValuation = nil }
        valueBills()

        // 4. Balance corrections carry a value in the main currency too.
        func value(_ money: Money, on date: Date) -> Money? {
            if money.currencyCode == code { return money }
            let rate = date < startOfToday
                ? ExchangeRateService.cachedHistoricalRate(for: date, from: money.currencyCode, to: code, calendar: calendar)
                : rates.rate(from: money.currencyCode, to: code)
            return rate.flatMap { Money.checked(major: money.decimalValue * $0, currencyCode: code) }
        }
        for index in cards.indices {
            guard let adjustments = cards[index].balanceAdjustments else { continue }
            cards[index].balanceAdjustments = adjustments.map { item in
                BalanceAdjustment(date: item.date, delta: item.delta, planDelta: value(item.delta, on: item.date),
                                  recordedBalance: item.recordedBalance, actualBalance: item.actualBalance, note: item.note)
            }
        }

        // 5. The budget is derived from cards and payments: derive it again.
        refreshOpeningCash()
        clampSetAsideToAvailable()

        // The file is written without being read back, and the next launch rejects
        // anything our own decoder refuses, falling back to the older copy. So prove
        // the new ledger reads back before saving it; otherwise undo the switch.
        guard let data = try? JSONEncoder().encode(snapshot),
              (try? JSONDecoder().decode(MoneySnapshot.self, from: data)) != nil else {
            restore(prior)
            return nil
        }

        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            cards = prior.cards
            return nil
        }
        return plan.limit
    }

    private func restore(_ prior: MoneySnapshot) {
        cards = prior.cards
        payments = prior.payments
        bills = prior.bills
        plan = prior.plan
    }
}
