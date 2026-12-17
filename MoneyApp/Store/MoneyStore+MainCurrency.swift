import Foundation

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
}
