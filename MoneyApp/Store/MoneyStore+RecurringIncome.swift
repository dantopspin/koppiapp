import Foundation

extension MoneyStore {
    /// Active scheduled recurring incomes, earliest expected date first.
    var activeRecurringIncomes: [RecurringIncome] {
        recurringIncomes
            .filter { income in
                income.isActive && (card(id: income.cardID)?.isActive == true)
            }
            .sorted {
                $0.nextExpectedDate < $1.nextExpectedDate
                    || ($0.nextExpectedDate == $1.nextExpectedDate && $0.id.uuidString < $1.id.uuidString)
            }
    }

    /// Expected recurring incomes whose expected date has arrived (due today or earlier).
    var dueRecurringIncomes: [RecurringIncome] {
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
        return activeRecurringIncomes.filter { $0.nextExpectedDate < endOfToday }
    }

    @discardableResult
    func saveRecurringIncome(_ income: RecurringIncome) -> Bool {
        guard !isWriteBlocked, !sharing.isActive else { return false }
        let name = income.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              income.amount.minorUnits > 0,
              let card = card(id: income.cardID),
              card.isActive,
              card.currencyCode == income.amount.currencyCode else { return false }
        var normalized = income
        normalized.name = String(name.prefix(TextLimit.name))
        let prior = recurringIncomes
        let priorPlan = plan
        let priorBills = bills
        if let index = recurringIncomes.firstIndex(where: { $0.id == normalized.id }) {
            let previous = recurringIncomes[index]
            // A sheet opened before confirmation must never rewind a paid occurrence.
            guard previous.lastConfirmedDate == normalized.lastConfirmedDate else { return false }
            if let confirmed = previous.lastConfirmedDate,
               calendar.startOfDay(for: normalized.nextExpectedDate) <= calendar.startOfDay(for: confirmed) {
                return false
            }
            normalized.anchorDay = calendar.isDate(previous.nextExpectedDate, inSameDayAs: normalized.nextExpectedDate)
                && previous.repeats == normalized.repeats ? previous.anchorDay : nil
            recurringIncomes[index] = normalized
        } else {
            recurringIncomes.append(normalized)
        }
        if writer == nil { persist(); return true }
        do {
            try saveRecurringIncomesDurably()
            return true
        } catch {
            recurringIncomes = prior
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    @discardableResult
    func cancelRecurringIncome(id: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive,
              let index = recurringIncomes.firstIndex(where: { $0.id == id }) else { return false }
        let prior = recurringIncomes
        let priorPlan = plan
        let priorBills = bills
        recurringIncomes[index].isActive = false
        if writer == nil { persist(); return true }
        do {
            try saveRecurringIncomesDurably()
            return true
        } catch {
            recurringIncomes = prior
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    /// Explicitly confirms receipt of a specific expected recurring income occurrence.
    /// - Requires `expectedDate` matching the current `nextExpectedDate` (occurrence-idempotent against double-taps/stale sheets).
    /// - Refuses to log future occurrences before their due date (`startOfDay(nextExpectedDate) <= startOfToday`).
    /// - Logs a real `moneyIn` payment, advances `nextExpectedDate`, and rolls back atomically on disk error.
    @discardableResult
    func confirmRecurringIncome(
        id: UUID,
        expectedDate: Date,
        receivedAmount: Money? = nil,
        receivedDate: Date? = nil
    ) -> Bool {
        refreshTransactionClock()
        guard !isWriteBlocked, !sharing.isActive,
              let index = recurringIncomes.firstIndex(where: { $0.id == id }) else { return false }
        let income = recurringIncomes[index]
        guard income.isActive,
              let card = card(id: income.cardID),
              card.isActive else { return false }

        // Mandatory occurrence-idempotency: caller's expectedDate must match the current unconfirmed occurrence.
        guard calendar.isDate(income.nextExpectedDate, inSameDayAs: expectedDate) else {
            return false
        }
        // Prevent logging a future salary early before its due date arrives.
        guard calendar.startOfDay(for: income.nextExpectedDate) <= startOfToday else {
            return false
        }

        let amount = receivedAmount ?? income.amount
        let date = receivedDate ?? now
        guard amount.minorUnits > 0, amount.currencyCode == card.currencyCode,
              date <= now else { return false }

        // Prevent duplicate confirmation for the same scheduled occurrence.
        if let lastConfirmed = income.lastConfirmedDate,
           calendar.isDate(lastConfirmed, inSameDayAs: income.nextExpectedDate) || lastConfirmed >= income.nextExpectedDate {
            return false
        }

        let payment = Payment(
            kind: .moneyIn,
            amount: amount,
            category: income.category,
            cardID: card.id,
            note: income.name,
            date: date
        )
        guard validatedPayment(payment) != nil,
              allowsAnchoredPaymentChange(from: nil, to: payment) else { return false }

        let priorIncomes = recurringIncomes
        let priorPayments = payments
        let priorPlan = plan
        let priorBills = bills

        payments.append(withPlanAmount(payment))
        recurringIncomes[index].anchorDay = income.resolvedAnchorDay(calendar: calendar)
        recurringIncomes[index].lastConfirmedDate = income.nextExpectedDate
        recurringIncomes[index].nextExpectedDate = income.nextDate(after: income.nextExpectedDate, calendar: calendar)
        if date < plan.start {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }

        if writer == nil {
            persist()
            return true
        }
        do {
            try saveRecurringIncomesDurably()
            return true
        } catch {
            recurringIncomes = priorIncomes
            payments = priorPayments
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    private func saveRecurringIncomesDurably() throws {
        try commitDurably()
    }
}
