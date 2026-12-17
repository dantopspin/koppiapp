import Foundation

extension MoneyStore {
    // MARK: Cards

    var activeCards: [Card] { cards.filter(\.isActive) }
    var archivedCards: [Card] { cards.filter { !$0.isActive } }

    func canArchiveCard(id: Card.ID) -> Bool {
        activeCards.count > 1 && activeCards.contains { $0.id == id && $0.balanceConfidence == nil }
    }

    /// Retires an account without deleting its historical transactions, balances, or analytics.
    /// Durably committed with full rollback if persistence fails.
    @discardableResult
    func archiveCard(id: Card.ID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive,
              canArchiveCard(id: id),
              let index = cards.firstIndex(where: { $0.id == id }) else { return false }
        let priorCards = cards
        let priorDefaultCardID = defaultCardID
        let priorIncomes = recurringIncomes
        let priorPlan = plan
        let priorBills = bills

        cards[index].isArchived = true
        if defaultCardID == id { defaultCardID = nil }
        for i in recurringIncomes.indices where recurringIncomes[i].cardID == id {
            recurringIncomes[i].isActive = false
        }
        refreshOpeningCash()
        clampSetAsideToAvailable()
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            cards = priorCards
            defaultCardID = priorDefaultCardID
            recurringIncomes = priorIncomes
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    /// Restores an archived account back to active selection.
    /// Durably committed with full rollback if persistence fails.
    @discardableResult
    func restoreCard(id: Card.ID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive,
              let index = cards.firstIndex(where: { $0.id == id }),
              !cards[index].isActive, cards[index].balanceConfidence == nil else { return false }
        let priorCards = cards
        let priorPlan = plan
        let priorBills = bills

        cards[index].isArchived = nil
        refreshOpeningCash()
        clampSetAsideToAvailable()
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            cards = priorCards
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    func hasLinkedSavingsGoal(cardID: Card.ID) -> Bool {
        savingsGoals.contains { $0.cardID == cardID }
    }

    /// Until card types exist, a negative tracked account is the payoff candidate.
    var creditCardPayoffPreset: (source: Card, destination: Card)? {
        guard let destination = activeCards.first(where: { !$0.isSpendable && balance(of: $0).isNegative }),
              let source = activeCards.first(where: { $0.isSpendable && $0.id != destination.id }) else { return nil }
        return (source, destination)
    }

    /// User-initiated mutation boundary. Check the actual card identity, not UI mode.
    /// The entitlement lookup is performed immediately before mutation, with no
    /// suspension after the final count/identity check.
    func saveCardWithEntitlement(
        _ card: Card,
        correcting original: Card? = nil,
        lookup: @MainActor () async -> Bool = { await PurchaseManager.hasActiveProEntitlement() }
    ) async throws {
        guard !isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
        if !cards.contains(where: { $0.id == card.id }), cards.count >= 2 {
            try await PurchaseManager.requireActivePro(lookup: lookup)
        }
        try Task.checkCancellation()
        guard !isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
        guard upsertCard(card, correcting: original) else { throw CocoaError(.validationMissingMandatoryProperty) }
    }

    func canChangeCurrency(of card: Card) -> Bool {
        card.balanceConfidence == nil && (card.balanceAdjustments ?? []).isEmpty && (card.statementBalances ?? []).isEmpty
            && (card.reconciliationCheckpoints ?? []).isEmpty
            && !hasLinkedSavingsGoal(cardID: card.id)
            && !recurringIncomes.contains { $0.cardID == card.id }
            && !payments.contains { $0.touchesCard(card.id) }
    }

    /// Internal ledger primitive for trusted setup, recovery and fixtures.
    /// User-created cards must go through saveCardWithEntitlement.
    @discardableResult
    func upsertCard(_ card: Card, correcting original: Card? = nil) -> Bool {
        guard plan.activation != .trackingOnly, !isWriteBlocked else { return false }
        if let original, self.card(id: card.id) != original { return false }
        let priorCards = cards
        let priorPlan = plan
        let priorBills = bills
        if let index = cards.firstIndex(where: { $0.id == card.id }) {
            let existing = cards[index]
            // Until an anchor-aware editor exists, preserve confidence and its
            // financial basis rather than accepting a reconstructed legacy Card.
            guard existing.balanceConfidence == nil, card.balanceConfidence == nil else { return false }
            guard existing.currencyCode == card.currencyCode || (canChangeCurrency(of: existing) && (existing.openingBalance == 0 || original != nil)) else { return false }
            var updated = card
            updated.balanceAdjustments = existing.balanceAdjustments
            updated.statementBalances = existing.statementBalances
            updated.reconciliationCheckpoints = existing.reconciliationCheckpoints
            updated.isArchived = existing.isArchived
            cards[index] = updated
        } else {
            guard card.balanceConfidence == nil, (card.statementBalances ?? []).isEmpty,
                  (card.reconciliationCheckpoints ?? []).isEmpty else { return false }
            cards.append(card)
        }
        refreshOpeningCash()
        clampSetAsideToAvailable()
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            cards = priorCards
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    /// Evidence-only save; no transactions, corrections, or opening-balance edits.
    @discardableResult
    func saveStatementBalances(_ evidence: [StatementBalanceEvidence], for expected: Card) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, evidence.count == 2,
              let index = cards.firstIndex(where: { $0.id == expected.id }),
              cards[index] == expected, expected.isActive,
              StatementBalanceEvidence.validStored(evidence, currency: expected.currencyCode),
              let opening = evidence.first(where: { $0.kind == .opening }),
              let closing = evidence.first(where: { $0.kind == .closing }),
              opening.source == closing.source, opening.day <= closing.day,
              let digest = opening.documentDigest, digest == closing.documentDigest,
              !cards.contains(where: { card in
                  card.id != expected.id && (card.statementBalances ?? []).contains { $0.documentDigest == digest }
              }) else { return false }
        var combined = expected.statementBalances ?? []
        var facts = Set(combined.map(\.fact))
        for item in evidence where facts.insert(item.fact).inserted { combined.append(item) }
        guard StatementBalanceEvidence.validStored(combined, currency: expected.currencyCode) else { return false }
        if combined == (expected.statementBalances ?? []) { return true }
        let prior = snapshot
        cards[index].statementBalances = combined
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            cards = prior.cards
            plan = prior.plan
            bills = prior.bills
            return false
        }
    }

    func canDeleteCard(id: Card.ID) -> Bool {
        guard cards.count > 1, let target = card(id: id), target.balanceConfidence == nil,
              !payments.contains(where: { $0.touchesCard(id) && protectsBalanceHistory($0) }) else { return false }
        return !target.isActive || activeCards.count > 1
    }

    /// Deletes a card and its payments. The last active card can't be deleted.
    /// Transfers touching the deleted card preserve the surviving card's leg as a
    /// dated balance adjustment so surviving balances and `plan.limit` stay exact.
    /// Durably committed with full rollback if persistence fails.
    @discardableResult
    func deleteCard(id: Card.ID) -> Bool {
        guard !isWriteBlocked, canDeleteCard(id: id) else { return false }
        let priorCards = cards
        let priorPayments = payments
        let priorStatementDeletions = deletedStatementIdentities
        let priorDeletedPaymentIDs = deletedPaymentIDs
        let priorCheckItems = checkItems
        let priorDefaultCardID = defaultCardID
        let priorSavingsGoals = savingsGoals
        let priorRecurringIncomes = recurringIncomes
        let priorTripBudgets = tripBudgets
        let priorPlan = plan
        let priorBills = bills

        let removedPayments = payments.filter { $0.touchesCard(id) }
        let removedPaymentIDs = Set(removedPayments.map(\.id))
        let removedAttachments = Set(removedPayments.compactMap(\.attachmentFilename))

        for payment in payments where payment.kind == .move && payment.touchesCard(id) {
            guard let destinationID = payment.destinationCardID,
                  let destinationAmount = payment.destinationAmount else { continue }
            if payment.cardID == id, destinationID != id,
               let survivingIndex = cards.firstIndex(where: { $0.id == destinationID }) {
                let receivedValue = payment.destinationPlanAmount ?? payment.planAmount
                let planDelta: Money? = receivedValue.currencyCode == currencyCode ? receivedValue : toPlanCurrency(destinationAmount)
                var adjustments = cards[survivingIndex].balanceAdjustments ?? []
                adjustments.append(BalanceAdjustment(date: payment.date, delta: destinationAmount, planDelta: planDelta))
                cards[survivingIndex].balanceAdjustments = adjustments
            } else if destinationID == id, payment.cardID != id,
                      let survivingIndex = cards.firstIndex(where: { $0.id == payment.cardID }) {
                let negatedDelta = Money(minorUnits: 0.subtractingClamped(payment.amount.minorUnits), currencyCode: payment.amount.currencyCode)
                let planSource: Money? = payment.planAmount.currencyCode == currencyCode ? payment.planAmount : toPlanCurrency(payment.amount)
                let negatedPlanDelta = planSource.map { Money(minorUnits: 0.subtractingClamped($0.minorUnits), currencyCode: $0.currencyCode) }
                var adjustments = cards[survivingIndex].balanceAdjustments ?? []
                adjustments.append(BalanceAdjustment(date: payment.date, delta: negatedDelta, planDelta: negatedPlanDelta))
                cards[survivingIndex].balanceAdjustments = adjustments
            }
        }
        cards.removeAll { $0.id == id }
        // Not `delete`: that reopens the bill a payment settled. The bills were
        // paid, whatever happens to the card they were paid from.
        payments.removeAll { $0.touchesCard(id) }
        recordPaymentDeletions(removedPayments)
        let removedCaptures = checkItems.filter { $0.suggestedCardID == id }.map(\.id)
        checkItems.removeAll { $0.suggestedCardID == id }
        retireCaptureIDs(removedCaptures)
        removeSavingsGoals(forCardID: id)
        recurringIncomes.removeAll { $0.cardID == id }
        pruneTripBudgetPayments(removedPaymentIDs)
        if defaultCardID == id { defaultCardID = nil }
        refreshOpeningCash()
        clampSetAsideToAvailable()

        let survivingAttachments = Set(payments.compactMap(\.attachmentFilename))
        let attachmentsToDelete = removedAttachments.subtracting(survivingAttachments)

        if writer == nil {
            if lastChange?.payment.touchesCard(id) == true { clearUndo() }
            persist()
            deleteAttachmentsPreservingRecovery(attachmentsToDelete)
            return true
        }
        do {
            try commitDurably()
            if lastChange?.payment.touchesCard(id) == true { clearUndo() }
            deleteAttachmentsPreservingRecovery(attachmentsToDelete)
            return true
        } catch {
            cards = priorCards
            payments = priorPayments
            deletedStatementIdentities = priorStatementDeletions
            deletedPaymentIDs = priorDeletedPaymentIDs
            checkItems = priorCheckItems
            defaultCardID = priorDefaultCardID
            restoreSavingsGoals(priorSavingsGoals)
            recurringIncomes = priorRecurringIncomes
            restoreTripBudgets(priorTripBudgets)
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    func setSpendable(_ isSpendable: Bool, forCardID id: Card.ID) {
        guard !isWriteBlocked else { return }
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        guard cards[index].isSpendable != isSpendable else { return }
        if isSpendable, hasLinkedSavingsGoal(cardID: id) || !cards[index].hasKnownBalance(at: effectiveDateCutoff) { return }
        cards[index].isSpendable = isSpendable
        refreshOpeningCash()
        clampSetAsideToAvailable()
        persist()
    }

    /// Correct the ledger at the current instant without changing opening balances.
    @discardableResult
    func setBankBalance(cardID: Card.ID, balance target: Money) -> Bool {
        reconcileAccount(cardID: cardID, actualBalance: target, note: nil)
    }

    /// Build the same ledger for the confirmation and the write. No persistence or notifications here.
    private func correction(cardID: Card.ID, target: Money, note: String?, expectedRecorded: Money?)
        -> (index: Int, card: Card, plan: SpendingPlan, bills: [Bill])? {
        guard !isWriteBlocked, !sharing.isActive, let index = cards.firstIndex(where: { $0.id == cardID }),
              cards[index].isActive,
              cards[index].currencyCode == target.currencyCode,
              cards[index].hasKnownBalance(at: effectiveDateCutoff),
              !protectsBalanceHistory(cardID: cardID, date: now) else { return nil }
        let recorded = balanceValuation(of: cards[index])
        // Saturated arithmetic is not evidence of an actual bank balance.
        // Reject even a zero-delta match when any intermediate sum overflowed.
        guard !recorded.hasOverflowed else { return nil }
        let current = recorded.balance
        // A widget or a day rollover can change the ledger while the sheet is open.
        if let expectedRecorded, current != expectedRecorded { return nil }
        let (delta, overflow) = target.minorUnits.subtractingReportingOverflow(current.minorUnits)
        guard !overflow else { return nil }
        guard delta != 0 else { return (index, cards[index], plan, bills) }
        let money = Money(minorUnits: delta, currencyCode: target.currencyCode)
        let valuation = toPlanCurrency(money)
        // Do not accept a spendable correction whose budget effect cannot be valued.
        guard !cards[index].isSpendable || valuation != nil else { return nil }
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let adjustment = BalanceAdjustment(
            date: now,
            delta: money,
            planDelta: valuation,
            recordedBalance: current,
            actualBalance: target,
            note: (cleanedNote?.isEmpty == false) ? cleanedNote : nil
        )
        var corrections = cards[index].balanceAdjustments ?? []
        corrections.append(adjustment)
        var updated = cards[index]
        updated.balanceAdjustments = corrections
        let projectedBalance = balanceValuation(of: updated)
        guard !projectedBalance.hasOverflowed, projectedBalance.balance == target else { return nil }
        var projected = plan
        var accounts = cards
        accounts[index] = updated
        if let limit = CycleRoller.limit(for: plan, payments: payments, cards: accounts, incomeBefore: effectiveDateCutoff) {
            projected.limit = limit
        } else if updated.isSpendable, let valuation {
            projected.limit = Money(minorUnits: max(0, plan.limit.minorUnits.addingClamped(valuation.minorUnits)), currencyCode: currencyCode)
        }
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if let reserve = projected.setAside {
            let cap = reserveCap(plan: projected, payments: payments, bills: expanded, rates: rates)
            let amount = min(reserve, cap)
            projected.setAside = amount == 0 ? nil : amount
        }
        return (index, updated, projected, expanded)
    }

    func reconciliationPreview(cardID: Card.ID, target: Money, baseline: Money) -> DailyAllowance? {
        guard let next = correction(cardID: cardID, target: target, note: nil, expectedRecorded: baseline) else { return nil }
        return AllowanceCalculator.compute(plan: next.plan, payments: payments.countedTowardDailyNumber(cards: cards), bills: next.bills, now: now, calendar: calendar, rates: rates)
    }

    /// Dated account reconciliation against an actual bank balance, outside income/expense totals.
    @discardableResult
    func reconcileAccount(cardID: Card.ID, actualBalance target: Money, note: String? = nil, expectedRecorded: Money? = nil) -> Bool {
        refreshTransactionClock()
        guard let next = correction(cardID: cardID, target: target, note: note, expectedRecorded: expectedRecorded) else { return false }
        let valuation = balanceValuation(of: cards[next.index])
        guard !valuation.hasOverflowed else { return false }
        let recorded = valuation.balance
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let checkpoint = ReconciliationCheckpoint(
            id: UUID(), date: now, recordedBalance: recorded, actualBalance: target,
            note: (cleanedNote?.isEmpty == false) ? cleanedNote : nil
        )
        var updated = next.card
        var checkpoints = updated.reconciliationCheckpoints ?? []
        checkpoints.append(checkpoint)
        guard ReconciliationCheckpoint.validStored(checkpoints, currency: updated.currencyCode) else { return false }
        updated.reconciliationCheckpoints = checkpoints
        guard updated.hasValidBalanceConfidence else { return false }
        let priorCards = cards
        let priorPlan = plan
        let priorBills = bills
        cards[next.index] = updated
        plan = next.plan
        bills = next.bills
        if writer == nil {
            persist()
            return true
        }
        do {
            try commitDurably()
            return true
        } catch {
            cards = priorCards
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    // MARK: Debts and your total

    /// Editors must match the record they opened. Nil means a genuinely new record.
    func saveDebt(_ debt: Debt, original: Debt?) -> Bool {
        if let original, original.id != debt.id { return false }
        guard debts.first(where: { $0.id == debt.id }) == original else { return false }
        return upsertDebt(debt)
    }

    @discardableResult
    func upsertDebt(_ debt: Debt) -> Bool {
        guard !isWriteBlocked else { return false }
        return commitDebtChange {
            if let index = debts.firstIndex(where: { $0.id == debt.id }) {
                // Editing details must not reopen a previously settled debt.
                var updated = debt
                updated.settledOn = debts[index].settledOn
                debts[index] = updated
            } else {
                debts.append(debt)
            }
        }
    }

    @discardableResult
    func settle(_ debt: Debt) -> Bool {
        guard !isWriteBlocked else { return false }
        refreshTransactionClock()
        guard let index = debts.firstIndex(where: { $0.id == debt.id && $0.isOpen }) else { return false }
        return commitDebtChange { debts[index].settledOn = now }
    }

    @discardableResult
    func reopen(_ debt: Debt) -> Bool {
        guard !isWriteBlocked,
              let index = debts.firstIndex(where: { $0.id == debt.id && !$0.isOpen }) else { return false }
        return commitDebtChange { debts[index].settledOn = nil }
    }

    @discardableResult
    func deleteDebt(_ debt: Debt) -> Bool {
        guard !isWriteBlocked, debts.contains(where: { $0.id == debt.id }) else { return false }
        return commitDebtChange { debts.removeAll { $0.id == debt.id } }
    }

    private func commitDebtChange(_ change: () -> Void) -> Bool {
        let priorDebts = debts
        let priorPlan = plan
        let priorBills = bills
        change()
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            debts = priorDebts
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    func saveThing(_ thing: OwnedThing, original: OwnedThing?) -> Bool {
        if let original, original.id != thing.id { return false }
        guard things.first(where: { $0.id == thing.id }) == original else { return false }
        return upsertThing(thing)
    }

    @discardableResult
    func upsertThing(_ thing: OwnedThing) -> Bool {
        guard !isWriteBlocked else { return false }
        let priorThings = things
        let priorPlan = plan
        let priorBills = bills
        if let index = things.firstIndex(where: { $0.id == thing.id }) {
            things[index] = thing
        } else {
            things.append(thing)
        }
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            things = priorThings
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    @discardableResult
    func deleteThing(_ thing: OwnedThing) -> Bool {
        guard !isWriteBlocked, things.contains(where: { $0.id == thing.id }) else { return false }
        let priorThings = things
        let priorPlan = plan
        let priorBills = bills
        things.removeAll { $0.id == thing.id }
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            things = priorThings
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    /// Reorder only current IDs, never replace asset values with a stale UI copy.
    @discardableResult
    func reorderThings(_ orderedIDs: [OwnedThing.ID]) -> Bool {
        guard !isWriteBlocked, orderedIDs.count == things.count,
              Set(orderedIDs).count == orderedIDs.count,
              Set(orderedIDs) == Set(things.map(\.id)) else { return false }
        if orderedIDs == things.map(\.id) { return true }
        let priorThings = things
        let priorPlan = plan
        let priorBills = bills
        let byID = Dictionary(grouping: things, by: \.id)
        let reordered = orderedIDs.compactMap { byID[$0]?.first }
        guard reordered.count == things.count else { return false }
        things = reordered
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            things = priorThings
            plan = priorPlan
            bills = priorBills
            return false
        }
    }

    func openDebtsValuation(_ direction: Debt.Direction) -> NetWorth.Valuation {
        let amounts = debts.filter { $0.isOpen && $0.direction == direction }.map(\.amount)
        return NetWorth.value(amounts, currencyCode: currencyCode) { toPlanCurrency($0) }
    }

    func openDebtsTotal(_ direction: Debt.Direction) -> Money {
        Money(minorUnits: openDebtsValuation(direction).minorUnits, currencyCode: currencyCode)
    }

    /// Explicit observation only. One frozen entry per civil day and currency;
    /// replacing today's observation requires an explicit fresh save.
    @discardableResult
    func saveNetWorthObservation() -> Bool {
        refreshTransactionClock()
        guard !isWriteBlocked, !sharing.isActive, !cards.isEmpty,
              let observation = NetWorthObservation.capture(worth: netWorth, currencyCode: currencyCode,
                at: now, calendar: calendar, usesCurrencyConversion:
                    cards.contains { $0.currencyCode != currencyCode } ||
                    things.contains { $0.value.currencyCode != currencyCode } ||
                    debts.contains { $0.isOpen && $0.amount.currencyCode != currencyCode }) else { return false }
        let previous = netWorthHistory
        var next = previous.filter { $0.dayKey != observation.dayKey }
        next.append(observation)
        guard NetWorthObservation.validStored(next) else { return false }
        return commitNetWorthHistory(next)
    }

    /// History is private evidence, not an asset or account. Removing it
    /// never modifies the actual balance or any underlying transaction.
    @discardableResult
    func deleteNetWorthObservation(_ expected: NetWorthObservation) -> Bool {
        guard !isWriteBlocked, !sharing.isActive,
              netWorthHistory.contains(expected) else { return false }
        return commitNetWorthHistory(netWorthHistory.filter { $0.id != expected.id })
    }

    private func commitNetWorthHistory(_ next: [NetWorthObservation]) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, NetWorthObservation.validStored(next) else { return false }
        let prior = snapshot
        netWorthHistory = next
        if writer == nil { persist(); return true }
        do {
            try commitDurably()
            return true
        } catch {
            netWorthHistory = prior.netWorthHistory
            plan = prior.plan
            bills = prior.bills
            return false
        }
    }

    var netWorth: NetWorth {
        let cutoff = effectiveDateCutoff
        let knownCards = cards.filter { $0.hasKnownBalance(at: cutoff) }
        let valuations = knownCards.map(balanceValuation(of:))
        var worth = NetWorth.compute(cardBalances: valuations.map { $0.balance }, things: things, debts: debts, currencyCode: currencyCode) { money in
            rates?.convert(money, to: currencyCode)
        }
        worth.hasUnknownAccountBalances = knownCards.count != cards.count
        if valuations.contains(where: { $0.hasOverflowed }) {
            worth.hasOverflowedComponents = true
        }
        return worth
    }
}
