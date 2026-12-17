import Foundation

extension MoneyStore {
    // MARK: Payments

    /// The activation offset already incorporates every movement strictly
    /// before this boundary. A later mutation must not count it a second time.
    /// Legacy accounts have no protected boundary.
    func protectsBalanceHistory(cardID: Card.ID, date: Date) -> Bool {
        guard let account = card(id: cardID),
              case .confirmedFrom(let boundary)? = account.balanceConfidence else { return false }
        return !date.timeIntervalSinceReferenceDate.isFinite || date < boundary
    }

    func protectsBalanceHistory(_ payment: Payment) -> Bool {
        protectsBalanceHistory(cardID: payment.cardID, date: payment.date) ||
            (payment.destinationCardID.map { protectsBalanceHistory(cardID: $0, date: payment.date) } ?? false)
    }

    /// Permit notes, categories, attachments and other non-movement metadata
    /// without moving the anchor. Reject both directions of boundary crossing,
    /// source/destination changes, amount/direction changes, insertion/deletion.
    func allowsAnchoredPaymentChange(from old: Payment?, to next: Payment?) -> Bool {
        let protected = old.map { protectsBalanceHistory($0) } == true ||
            next.map { protectsBalanceHistory($0) } == true
        guard protected else { return true }
        guard let old, let next else { return false }
        return old.id == next.id && old.date == next.date &&
            old.cardID == next.cardID && old.destinationCardID == next.destinationCardID &&
            old.kind == next.kind && old.amount == next.amount &&
            old.destinationAmount == next.destinationAmount
    }

    /// Inserts a new payment or replaces the one with the same id.
    /// `isQuickLog`: a one-tap log from Today, offered back as "Logged …" for
    /// `FinancialInteractionTiming.quickLogUndoWindow` instead of the usual "Saved …".
    @discardableResult
    func save(_ payment: Payment, isQuickLog: Bool = false) -> Bool {
        savePayment(payment, isQuickLog: isQuickLog, requireDurable: false, resolvingCheckItem: nil)
    }

    private func savePayment(_ payment: Payment, isQuickLog: Bool = false, requireDurable: Bool, resolvingCheckItem: CheckItem.ID?) -> Bool {
        refreshTransactionClock()
        saveProblem = isWriteBlocked ? .unavailable : .cardOrCurrency
        guard var payment = validatedPayment(payment) else { return false }
        let existingIndex = payments.firstIndex { $0.id == payment.id }
        let old = existingIndex.map { payments[$0] }
        guard allowsAnchoredPaymentChange(from: old, to: payment) else {
            saveProblem = .unavailable
            return false
        }
        // The ordinary editor reconstructs payment form fields. Keep the split,
        // unless it is explicitly removed in its dedicated editor.
        if let old, let allocations = old.categoryAllocations {
            guard payment.amount == old.amount, payment.kind == old.kind, payment.category == old.category,
                  payment.categoryAllocations == nil || payment.categoryAllocations == allocations else {
                saveProblem = .allocatedExpense
                return false
            }
            payment.categoryAllocations = allocations
        } else if payment.categoryAllocations != nil {
            saveProblem = .allocatedExpense
            return false
        }
        let attachmentChanged = old?.attachmentFilename != payment.attachmentFilename
        let prior = (attachmentChanged || requireDurable || resolvingCheckItem != nil) && writer != nil ? snapshot : nil
        if let old {
            // Editing an imported payment must not drop its original source identity.
            payment.statementProvenance = old.statementProvenance
            payment.additionalStatementProvenance = old.additionalStatementProvenance
            payment.bankAlertEvidence = old.bankAlertEvidence
            // Ordinary edits cannot forge or silently replace an explicit link.
            // A change to income removes the expense-only relationship.
            payment.linkedTransferID = payment.kind == .moneyOut ? old.linkedTransferID : nil
            payment.refundedPurchaseID = payment.kind == .moneyIn && payment.category == .refund ? old.refundedPurchaseID : nil
            // Replacing/removing the photo removes its extracted metadata.
            payment.receiptEvidence = !attachmentChanged && payment.kind == .moneyOut ? old.receiptEvidence : nil
            if old.addedBy != nil { saveProblem = .addedBySomeoneElse; return false }
            if (old.kind == .move) != (payment.kind == .move) { saveProblem = .changesKind; return false }
            if payment.cardID != old.cardID, card(id: payment.cardID)?.isActive != true {
                post(.paymentNeedsMatchingCard)
                return false
            }
            if payment.kind == .move, payment.destinationCardID != old.destinationCardID,
               payment.destinationCardID.flatMap({ card(id: $0)?.isActive }) != true {
                post(.paymentNeedsMatchingCard)
                return false
            }
        } else {
            guard payment.linkedTransferID == nil, payment.refundedPurchaseID == nil,
                  !deletedPaymentIDs.contains(payment.id),
                  payment.receiptEvidence.map({ !sharing.isActive && payment.attachmentFilename != nil &&
                    $0.currencyCode == payment.amount.currencyCode && $0.breakdown.total == payment.amount.minorUnits }) ?? true else { return false }
            guard payment.hasConsistentStatementEvidence,
                  payment.statementProvenance?.booking.map({ booking in
                      payment.kind != .move && booking.matches(amount: payment.amount, incoming: payment.kind == .moneyIn)
                  }) ?? true,
                  (payment.additionalStatementProvenance ?? []).isEmpty else { return false }
            let identities = Set(payment.statementIdentities)
            if !identities.isEmpty {
                guard identities.isDisjoint(with: deletedStatementIdentities),
                      payments.allSatisfy({ identities.isDisjoint(with: $0.statementIdentities) }) else { return false }
            }
            guard card(id: payment.cardID)?.isActive == true else {
                post(.paymentNeedsMatchingCard)
                return false
            }
            if payment.kind == .move, payment.destinationCardID.flatMap({ card(id: $0)?.isActive }) != true {
                post(.paymentNeedsMatchingCard)
                return false
            }
        }
        // A linked payment settles a specific obligation. A generic edit
        // must not change its amount, direction or identity behind that bill.
        if let old, old.billID != payment.billID { saveProblem = .settlesBill; return false }
        if let billID = payment.billID {
            guard payment.kind == .moneyOut else { saveProblem = .settlesBill; return false }
            if old == nil {
                guard let index = bills.firstIndex(where: { $0.id == billID }), matchingBills(for: payment).contains(where: { $0.id == billID }) else { saveProblem = .settlesBill; return false }
                bills[index].paidOn = payment.date
            }
            if let old {
            // Only the payment that marks the bill paid is tied to it. One from a
            // cycle that closed before occurrences existed edits like any other.
            if let billIndex = bills.firstIndex(where: { $0.id == billID && $0.paidOn == old.date }) {
                guard payment.amount == old.amount else { saveProblem = .settlesBill; return false }
                guard payment.date == old.date || payment.date <= now else { saveProblem = .billPaidInFuture; return false }
                bills[billIndex].paidOn = payment.date
            }
            }
        }
        if let old, old.amount.currencyCode == payment.amount.currencyCode, old.planAmount.currencyCode == currencyCode, old.date == payment.date {
            payment.planRate = old.planRate
            payment.historicalFX = old.historicalFX
            payment.historicalFXPending = old.historicalFXPending
            payment.addedBy = old.addedBy
        } else {
            // A form-supplied snapshot cannot carry a prior day's provenance.
            payment.historicalFX = nil
            payment.historicalFXPending = nil
            if old != nil { payment.planRate = nil }
        }
        if payment.kind == .move {
            guard let valued = valuedTransfer(payment, previous: old) else {
                saveProblem = .needsRate
                post(.paymentNeedsMatchingCard)
                return false
            }
            payment = valued
        } else {
            payment = withPlanAmount(payment)
        }
        if let existingIndex {
            payments[existingIndex] = payment
            if !payment.isSpending { pruneTripBudgetPayments([payment.id]) }
        } else {
            payments.append(payment)
        }
        if let resolvingCheckItem {
            checkItems.removeAll { $0.id == resolvingCheckItem }
        }
        if payment.date < plan.start || (old.map { $0.date < plan.start } ?? false) {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        if let prior {
            do {
                try commitPaymentChanges(restoring: prior)
            } catch {
                saveProblem = .unavailable
                return false
            }
            if let filename = old?.attachmentFilename,
               !payments.contains(where: { $0.attachmentFilename == filename }) {
                deleteAttachmentsPreservingRecovery([filename])
            }
        } else {
            persist()
        }
        if old == nil {
            if isQuickLog {
                offerUndo(.quickLogged(payment), window: FinancialInteractionTiming.quickLogUndoWindow)
            } else {
                offerUndo(.saved(payment))
            }
        } else if lastChange?.payment.id == payment.id {
            clearUndo()
        }
        saveProblem = nil
        return true
    }

    /// Resolve only existing, unambiguous records. Missing or incompatible
    /// transfers leave the fee intact and are not treated as a new movement.
    func linkedTransfer(for fee: Payment) -> Payment? {
        guard payments.filter({ $0.id == fee.id }).count == 1,
              payments.first(where: { $0.id == fee.id }) == fee,
              let id = fee.linkedTransferID else { return nil }
        let matches = payments.filter { $0.id == id }
        guard matches.count == 1, let transfer = matches.first, fee.isFee(for: transfer) else { return nil }
        return transfer
    }

    /// Set or clear a relationship between already recorded transactions.
    /// A nil transfer unlinks; it never deletes or changes the fee amount.
    @discardableResult
    func setTransferFeeLink(for expectedFee: Payment, to expectedTransfer: Payment?,
                            ledgerGeneration generation: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              expectedFee.isEveryday, expectedFee.addedBy == nil, expectedFee.amount.minorUnits > 0,
              payments.filter({ $0.id == expectedFee.id }).count == 1,
              let index = payments.firstIndex(where: { $0.id == expectedFee.id }),
              payments[index] == expectedFee else { return false }
        var next = expectedFee
        next.linkedTransferID = expectedTransfer?.id
        if let transfer = expectedTransfer {
            guard payments.filter({ $0.id == transfer.id }).count == 1,
                  payments.first(where: { $0.id == transfer.id }) == transfer,
                  next.isFee(for: transfer) else { return false }
        }
        guard next.hasValidTransferFeeLink else { return false }
        guard next != expectedFee else { return true }
        let prior = snapshot
        payments[index] = next
        do {
            try commitPaymentChanges(restoring: prior)
            if lastChange?.payment.id == expectedFee.id { clearUndo() }
            return true
        } catch { return false }
    }

    /// Resolve a purchase only if all linked credits remain compatible and
    /// their total is within the purchase amount. Deletion never erases a credit.
    func linkedPurchase(for refund: Payment) -> Payment? {
        guard payments.filter({ $0.id == refund.id }).count == 1,
              payments.first(where: { $0.id == refund.id }) == refund,
              let id = refund.refundedPurchaseID else { return nil }
        let matches = payments.filter { $0.id == id }
        guard matches.count == 1, let purchase = matches.first, refund.isRefund(for: purchase),
              refundSummary(for: purchase) != nil else { return nil }
        return purchase
    }

    /// Purchase-level net cost only. Never feeds gross budget totals or cash
    /// flows, which already account for the independently recorded refund.
    func refundSummary(for purchase: Payment) -> (refunded: Money, remaining: Money)? {
        guard payments.filter({ $0.id == purchase.id }).count == 1,
              payments.first(where: { $0.id == purchase.id }) == purchase else { return nil }
        let linked = payments.filter { $0.refundedPurchaseID == purchase.id }
        guard let remaining = purchase.remainingRefundableUnits(linkedRefunds: linked) else { return nil }
        return (Money(minorUnits: purchase.amount.minorUnits - remaining, currencyCode: purchase.amount.currencyCode),
                Money(minorUnits: remaining, currencyCode: purchase.amount.currencyCode))
    }

    /// Compatible candidates, with exact remaining capacity after excluding
    /// the credit being reviewed. No fuzzy auto-linking or FX inference.
    func refundPurchaseCandidates(for refund: Payment) -> [Payment] {
        guard refund.kind == .moneyIn, refund.category == .refund, refund.addedBy == nil,
              refund.amount.minorUnits > 0 else { return [] }
        let counts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        let byPurchase = Dictionary(grouping: payments.filter { $0.id != refund.id && $0.refundedPurchaseID != nil },
                                    by: { $0.refundedPurchaseID })
        return payments.filter { purchase in
            guard counts[purchase.id] == 1 else { return false }
            var next = refund
            next.refundedPurchaseID = purchase.id
            guard next.isRefund(for: purchase),
                  let remaining = purchase.remainingRefundableUnits(linkedRefunds: byPurchase[purchase.id] ?? []) else { return false }
            return next.amount.minorUnits <= remaining
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    @discardableResult
    func setRefundPurchaseLink(for expectedRefund: Payment, to expectedPurchase: Payment?,
                               ledgerGeneration generation: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              expectedRefund.kind == .moneyIn, expectedRefund.category == .refund,
              expectedRefund.addedBy == nil, expectedRefund.amount.minorUnits > 0,
              payments.filter({ $0.id == expectedRefund.id }).count == 1,
              let index = payments.firstIndex(where: { $0.id == expectedRefund.id }),
              payments[index] == expectedRefund else { return false }
        var next = expectedRefund
        next.refundedPurchaseID = expectedPurchase?.id
        if let expectedPurchase {
            guard refundPurchaseCandidates(for: expectedRefund).contains(expectedPurchase) else { return false }
        }
        guard next.hasValidRefundLink else { return false }
        guard next != expectedRefund else { return true }
        let prior = snapshot
        payments[index] = next
        do {
            try commitPaymentChanges(restoring: prior)
            if lastChange?.payment.id == expectedRefund.id { clearUndo() }
            return true
        } catch { return false }
    }

    /// Explicit stale-checked allocation change. The movement, source
    /// evidence, and plan valuation stay unchanged.
    @discardableResult
    func setCategoryAllocations(_ allocations: [CategoryAllocation]?, for expected: Payment,
                                ledgerGeneration generation: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              expected.isEveryday, expected.addedBy == nil,
              let index = payments.firstIndex(where: { $0.id == expected.id }),
              payments[index] == expected else { return false }
        var next = expected
        next.categoryAllocations = allocations
        if let allocations {
            guard let first = allocations.first else { return false }
            next.category = first.category
        }
        let allowed = Set(categories(isIncome: false))
        guard next.hasValidCategoryAllocations,
              next.allocatedCategories.allSatisfy({ allowed.contains($0) }) else { return false }
        guard next != expected else { return true }
        let prior = snapshot
        payments[index] = next
        do {
            try commitPaymentChanges(restoring: prior)
            if lastChange?.payment.id == expected.id { clearUndo() }
            return true
        } catch { return false }
    }

    /// Same-account, same-currency, same-day amount matches are suggestions,
    /// not proof of identity. Keep all candidates, including attached receipts.
    func receiptMatches(amount: Money, cardID: Card.ID, date: Date) -> [Payment] {
        payments.filter {
            $0.kind == .moneyOut && $0.cardID == cardID && $0.amount == amount
                && calendar.isDate($0.date, inSameDayAs: date)
        }.sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }
    }

    /// Metadata-only, stale-checked link to an existing local expense.
    /// Caller owns the in-flight file and deletes it on failure, releases on success.
    @discardableResult
    func attachReviewedReceipt(filename: String, evidence: ReceiptEvidence?, to expected: Payment,
                               ledgerGeneration generation: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              expected.kind == .moneyOut, expected.addedBy == nil,
              expected.attachmentFilename == nil, expected.receiptEvidence == nil,
              let index = payments.firstIndex(where: { $0.id == expected.id }),
              payments[index] == expected, !deletedPaymentIDs.contains(expected.id),
              filename.hasSuffix(".jpg"), UUID(uuidString: String(filename.dropLast(4))) != nil,
              AttachmentStore.isProtectedInFlight(filename),
              !payments.contains(where: { $0.attachmentFilename == filename }),
              lastChange?.payment.attachmentFilename != filename,
              FileManager.default.fileExists(atPath: receiptDirectory.appending(path: filename).path(percentEncoded: false)),
              evidence.map({ $0.isValid && $0.currencyCode == expected.amount.currencyCode &&
                  $0.breakdown.total == expected.amount.minorUnits }) ?? true else { return false }
        var next = expected
        next.attachmentFilename = filename
        next.receiptEvidence = evidence
        guard next.hasValidReceiptEvidence else { return false }
        let prior = snapshot
        payments[index] = next
        do {
            try commitPaymentChanges(restoring: prior)
            if lastChange?.payment.id == expected.id { clearUndo() }
            return true
        } catch {
            return false
        }
    }

    /// A reviewed draft must still belong to the same ledger and the same source record.
    /// A caught item can be edited before it becomes a payment.
    @discardableResult
    func saveReviewedPayment(_ payment: Payment, original: Payment?, ledgerGeneration expectedGeneration: UUID, billID: Bill.ID? = nil) -> Bool {
        saveProblem = .unavailable
        guard !isWriteBlocked, ledgerGeneration == expectedGeneration else { return false }
        let current = payments.first(where: { $0.id == payment.id })
        let caught = checkItems.first(where: { $0.id == payment.id })
        if let original {
            guard original.id == payment.id else { return false }
            if let current {
                guard current == original else { return false }
            } else {
                guard caught?.asPayment == original else { return false }
            }
        } else {
            guard current == nil, caught == nil else { return false }
        }
        var reviewed = payment
        // The editor can reconstruct a Payment. Retain original evidence
        // independently of edits to its merchant, account or amount.
        reviewed.bankAlertEvidence = current?.bankAlertEvidence ?? caught?.bankAlertEvidence
        if let billID {
            guard current == nil, matchingBills(for: payment).contains(where: { $0.id == billID }) else { return false }
            reviewed.billID = billID
        }
        return savePayment(reviewed, requireDurable: true, resolvingCheckItem: current == nil ? caught?.id : nil)
    }

    /// Exact amount and currency, unpaid occurrence in this cycle (including overdue).
    func matchingBills(for payment: Payment) -> [Bill] {
        guard payment.kind == .moneyOut, payment.categoryAllocations == nil, plan.contains(payment.date), payment.date <= now else { return [] }
        return bills.filter { !$0.isPaid && $0.dueDate < plan.end && $0.amount == payment.amount }
            .sorted { $0.dueDate < $1.dueDate }
    }

    @discardableResult
    func saveMatchingBill(_ payment: Payment, billID: Bill.ID) -> Bool {
        guard !payments.contains(where: { $0.id == payment.id }) else { return false }
        var linked = payment
        linked.billID = billID
        return save(linked)
    }

    var paydayIncomeSuggestion: Money? {
        guard paydayIncomeCard != nil else { return nil }
        return plan.pendingPaydayIncome
    }

    var paydayIncomeCard: Card? {
        guard !isWriteBlocked, !sharing.isActive, plan.contains(now),
              let pending = plan.pendingPaydayIncome, pending.currencyCode == currencyCode,
              let previous = archivedCycles.last, previous.end == plan.start, previous.start < previous.end else { return nil }
        let (cards, payments) = (self.cards, self.payments)
        if let cached = paySourceCache, cached.payments == paymentsRevision,
           cached.cards == cardsRevision, cached.plan == planRevision, cached.archive == archivedCyclesRevision {
            return cached.id.flatMap { card(id: $0) }
        }
        // Revalidate legacy prompts and edits. Even a scheduled pay entry
        // for the current period must not be duplicated by a one-tap repeat.
        let pay = CycleRoller.singlePay(in: previous.start..<previous.end, currency: currencyCode,
                                         cards: cards, payments: payments)
        let hasPay = payments.contains { $0.kind == .moneyIn && $0.category == .income && plan.contains($0.date) }
        let id = !hasPay && pay?.amount == pending ? pay?.cardID : nil
        paySourceCache = (paymentsRevision, cardsRevision, planRevision, archivedCyclesRevision, id)
        return id.flatMap { card(id: $0) }
    }

    func dismissPaydayIncomeSuggestion() {
        guard plan.pendingPaydayIncome != nil, !isWriteBlocked else { return }
        plan.pendingPaydayIncome = nil
        persist()
    }

    @discardableResult
    func logPaydayIncome(cardID: Card.ID, amount: Money) -> Bool {
        refreshTransactionClock()
        guard paydayIncomeSuggestion == amount, paydayIncomeCard?.id == cardID, amount.minorUnits > 0,
              let card = card(id: cardID), card.isActive, card.isSpendable, card.currencyCode == amount.currencyCode else { return false }
        guard save(Payment(kind: .moneyIn, amount: amount, category: .income, cardID: cardID, note: AppLanguage.localized("Payday"), date: now)) else { return false }
        dismissPaydayIncomeSuggestion()
        return true
    }

    /// Reject invalid local payment references rather than corrupt card balances.
    ///
    /// The card must exist and must be denominated in the payment's currency.
    /// A euro purchase on a sterling card debits sterling at the bank's rate,
    /// not euros, so recording EUR against that card would make its balance
    /// describe money the account never held.
    ///
    /// Cross-currency is still supported, and this is what supports it: a card
    /// may be denominated in any currency, and `withPlanAmount` converts its
    /// payments into the plan's currency, holding `planRate` so the figure
    /// stays fixed at what it was worth on the day.
    func validatedPayment(_ payment: Payment) -> Payment? {
        guard !isWriteBlocked, payment.amount.minorUnits > 0, payment.hasValidCategoryAllocations, payment.hasValidReceiptEvidence,
              payment.categoryAllocations?.allSatisfy({ categories(isIncome: false).contains($0.category) }) ?? true,
              let card = card(id: payment.cardID), card.currencyCode == payment.amount.currencyCode else {
            post(.paymentNeedsMatchingCard)
            return nil
        }
        if payment.kind == .move {
            // Both actual account amounts must be present. Equal-currency moves
            // must conserve their units; fees are separate expense records.
            guard payment.billID == nil, payment.addedBy == nil,
                  let destinationID = payment.destinationCardID, destinationID != card.id,
                  let destination = self.card(id: destinationID),
                  let credited = payment.destinationAmount,
                  credited.minorUnits > 0, destination.currencyCode == credited.currencyCode,
                  credited.currencyCode != payment.amount.currencyCode || credited == payment.amount
            else { post(.paymentNeedsMatchingCard); return nil }
        } else if payment.destinationCardID != nil || payment.destinationAmount != nil {
            post(.paymentNeedsMatchingCard)
            return nil
        }
        return payment
    }

    /// Freeze both valuations at entry. If one leg is in the plan currency,
    /// the actual exchange defines the other leg's value; otherwise a usable
    /// reference rate is needed. A note-only edit needs no live FX lookup.
    private func valuedTransfer(_ transfer: Payment, previous: Payment?) -> Payment? {
        guard let received = transfer.destinationAmount else { return nil }
        var result = transfer
        result.historicalFX = nil
        result.historicalFXPending = nil
        let sent = transfer.amount
        if let previous, previous.date == transfer.date,
           previous.amount == sent, previous.destinationAmount == received,
           previous.planAmount.currencyCode == currencyCode,
           let priorDestination = previous.destinationPlanAmount, priorDestination.currencyCode == currencyCode {
            result.planAmount = previous.planAmount
            result.planRate = previous.planRate
            result.destinationPlanAmount = priorDestination
            result.destinationPlanRate = previous.destinationPlanRate
            return result
        }
        let value: Money
        if sent.currencyCode == currencyCode { value = sent }
        else if received.currencyCode == currencyCode { value = received }
        else {
            let historicalRate = previous.flatMap { old in
                old.date == transfer.date && old.amount.currencyCode == sent.currencyCode && old.planAmount.currencyCode == currencyCode ? old.planRate : nil
            }
            let datedRate = transfer.date < startOfToday
                ? ExchangeRateService.cachedHistoricalRate(for: transfer.date, from: sent.currencyCode, to: currencyCode, calendar: calendar)
                : rates?.rate(from: sent.currencyCode, to: currencyCode)
            guard let rate = historicalRate ?? datedRate,
                  let converted = Money.checked(major: sent.decimalValue * rate, currencyCode: currencyCode),
                  converted.minorUnits > 0 else { return nil }
            value = converted
        }
        result.planAmount = value
        result.destinationPlanAmount = value
        result.planRate = sent.currencyCode == currencyCode ? nil : value.decimalValue / sent.decimalValue
        result.destinationPlanRate = received.currencyCode == currencyCode ? nil : value.decimalValue / received.decimalValue
        return result
    }

    /// Single source of truth for payment deletion permission across Today, History, and bulk actions.
    func canDeletePayment(_ payment: Payment) -> Bool {
        !isWriteBlocked && payment.addedBy == nil && !protectsBalanceHistory(payment)
    }

    /// Removes a payment. Offers Undo unless the delete is itself an undo.
    func delete(_ payment: Payment, offersUndo: Bool = true) {
        _ = deletePayment(payment, offersUndo: offersUndo)
    }

    @discardableResult
    private func deletePayment(_ payment: Payment, offersUndo: Bool) -> Bool {
        guard let payment = payments.first(where: { $0.id == payment.id }), canDeletePayment(payment) else { return false }
        let prior = snapshot
        var place = UndoableChange.Place(of: payment.id, in: payments)
        place.tripIDs = Set(tripBudgets.filter { $0.paymentIDs.contains(payment.id) }.map(\.id))
        pruneTripBudgetPayments([payment.id])
        payments.removeAll { $0.id == payment.id }
        recordPaymentDeletions([payment])
        var billPaidOn: Date?
        if let billID = payment.billID, let index = bills.firstIndex(where: { $0.id == billID && $0.paidOn == payment.date }) {
            billPaidOn = bills[index].paidOn
            bills[index].paidOn = nil
        }
        if payment.date < plan.start {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        do { try commitPaymentChanges(restoring: prior) } catch { return false }
        if offersUndo {
            offerUndo(.deleted(payment, billPaidOn: billPaidOn, place: place))
        } else if let filename = payment.attachmentFilename, writer != nil,
                  !payments.contains(where: { $0.attachmentFilename == filename }) {
            deleteAttachmentsPreservingRecovery([filename])
        }
        return true
    }

    /// Swipe right in History: copy a payment to now.
    func duplicate(_ payment: Payment) {
        guard payment.categoryAllocations == nil else { return }
        refreshTransactionClock()
        let copy = Payment(
            kind: payment.kind,
            amount: payment.amount,
            planAmount: payment.planAmount,
            category: payment.category,
            cardID: payment.cardID,
            note: payment.note,
            date: now,
            destinationCardID: payment.destinationCardID,
            destinationAmount: payment.destinationAmount
        )
        save(copy)
    }

    /// Reverses the last save or delete: from the tab bar's Undo, or a shake.
    func undoLastChange() {
        guard !isWriteBlocked, let change = lastChange else { return }
        switch change {
        case .saved(let payment), .quickLogged(let payment):
            if deletePayment(payment, offersUndo: false) { clearUndo() }
        case .savedBatch(let batch, let billSeries):
            undoBatch(batch, billSeries: billSeries)
        case .deleted(let payment, let billPaidOn, let place):
            let legacyMove = payment.kind == .move && payment.destinationCardID == nil && payment.destinationAmount == nil
            guard !isWriteBlocked, allowsAnchoredPaymentChange(from: nil, to: payment),
                  (legacyMove ? card(id: payment.cardID)?.currencyCode == payment.amount.currencyCode : validatedPayment(payment) != nil), !payments.contains(where: { $0.id == payment.id }) else { clearUndo(); return }
            // A bank transaction may have been reimported with a new local
            // UUID while this deletion was still undoable. Do not resurrect
            // a second movement with the same authoritative source identity.
            let identities = Set(payment.statementIdentities)
            if payments.contains(where: { !identities.isDisjoint(with: $0.statementIdentities) }) {
                clearUndo()
                return
            }
            if let billID = payment.billID, billPaidOn != nil {
                guard bills.contains(where: { $0.id == billID && !$0.isPaid }),
                      !payments.contains(where: { $0.billID == billID }) else { clearUndo(); return }
            }
            let prior = snapshot
            deletedStatementIdentities.removeAll { identities.contains($0) }
            deletedPaymentIDs.removeAll { $0 == payment.id }
            payments.insert(payment, at: place.index(in: payments))
            restoreTripMembership(payment.id, in: place.tripIDs)
            if let billPaidOn, let billID = payment.billID, let index = bills.firstIndex(where: { $0.id == billID && $0.paidOn == nil }) {
                bills[index].paidOn = billPaidOn
            }
            if payment.date < plan.start {
                refreshOpeningCash()
                clampSetAsideToAvailable()
            }
            do {
                try commitPaymentChanges(restoring: prior)
                clearUndo()
            } catch {
                // Keep Undo and its attachment alive until the write succeeds.
                return
            }
        }
    }

    /// All or nothing: the payments still there and the bills made with them go
    /// in one write. Keeps Undo if that write fails.
    private func undoBatch(_ batch: [Payment], billSeries: Set<UUID>) {
        let ids = Set(batch.map(\.id))
        let saved = payments.filter { ids.contains($0.id) }
        guard saved.allSatisfy(canDeletePayment) else { clearUndo(); return }
        let prior = snapshot
        pruneTripBudgetPayments(ids)
        payments.removeAll { ids.contains($0.id) }
        recordPaymentDeletions(saved)
        bills.removeAll { billSeries.contains($0.recurringID) }
        do { try commitPaymentChanges(restoring: prior) } catch { return }
        clearUndo()
    }

    /// "Mark paid": records the bill's payment and marks it paid today.
    /// Plan's split: put money aside before payday. Clamped to what's free; 0 clears it.
    func setAside(_ minorUnits: Int) {
        guard !isWriteBlocked else { return }
        let value = min(max(0, minorUnits), maxSetAside)
        plan.setAside = value == 0 ? nil : value
        persist()
    }

    /// One − / + step on Put aside, from the amount saved now rather than one a view
    /// read earlier: a held button repeats faster than the view redraws, and each
    /// repeat has to build on the last.
    func stepSetAside(by delta: Int) {
        setAside(PlanSetAsideStepper.stepped(plan.setAside ?? 0, by: delta, max: maxSetAside))
    }

    /// The occurrence kept beyond payday is shown, but belongs to the next cycle.
    func canMarkPaid(_ bill: Bill) -> Bool {
        !isWriteBlocked && !bill.isPaid && bill.dueDate < plan.end
    }

    /// Candidate accounts must hold the bill's actual currency. No FX guess.
    func billPaymentAccounts(for bill: Bill) -> [Card] {
        activeCards.filter { $0.currencyCode == bill.amount.currencyCode }
    }

    @discardableResult
    func markPaid(_ bill: Bill, from accountID: Card.ID? = nil) -> Bool {
        refreshTransactionClock()
        guard !isWriteBlocked else { return false }
        guard let index = bills.firstIndex(where: { $0.id == bill.id }), !bills[index].isPaid, bills[index].dueDate < plan.end else { return false }
        let current = bills[index]
        let candidates = billPaymentAccounts(for: current)
        let chosen: Card?
        if let accountID {
            // Revalidate the exact bill and account selected before the dialog.
            guard current.amount == bill.amount, current.dueDate == bill.dueDate else { return false }
            chosen = candidates.first { $0.id == accountID }
        } else {
            // Legacy non-interactive callers keep their established default.
            chosen = candidates.first { $0.id == defaultCard?.id }
                ?? candidates.first(where: \.isSpendable)
                ?? candidates.first
        }
        guard let cardID = chosen?.id else { post(.paymentNeedsMatchingCard); return false }
        let payment = Payment(amount: current.amount, category: current.category ?? .bills, cardID: cardID, note: current.name, date: now, billID: current.id)
        guard validatedPayment(payment) != nil, allowsAnchoredPaymentChange(from: nil, to: payment) else { return false }
        let recorded = withPlanAmount(payment)
        let prior = snapshot
        bills[index].paidOn = now
        payments.append(recorded)
        do { try commitPaymentChanges(restoring: prior) } catch { return false }
        offerUndo(.saved(recorded))
        return true
    }

    /// "Save all": payments said out loud. Repeating ones also become bills,
    /// next due one period from now.
    @discardableResult
    func saveSpoken(_ items: [SpokenPayment], cardID: Card.ID, persistImmediately: Bool = true) -> Bool {
        refreshTransactionClock()
        // Said out loud, an amount is in the currency of the card it goes on.
        guard !isWriteBlocked, let targetCard = card(id: cardID), targetCard.isActive, !items.isEmpty,
              !protectsBalanceHistory(cardID: cardID, date: now),
              items.allSatisfy({ $0.minorUnits > 0 && $0.kind != .move }),
              items.allSatisfy({ item in
                  item.repeats == nil || item.kind != .moneyOut || toPlanCurrency(Money(minorUnits: item.minorUnits, currencyCode: targetCard.currencyCode)) != nil
              })
        else { post(.paymentNeedsMatchingCard); return false }
        let code = targetCard.currencyCode
        for item in items {
            let amount = Money(minorUnits: item.minorUnits, currencyCode: code)
            payments.append(withPlanAmount(Payment(kind: item.kind, amount: amount, category: item.category, cardID: cardID, note: item.note, date: now)))
            if let repeats = item.repeats, item.kind == .moneyOut {
                var bill = Bill(name: item.note, amount: amount, dueDate: nextDueDate(after: now, repeats: repeats), repeats: repeats, systemImage: categorySymbol(item.category), category: item.category)
                bill.planValuation = toPlanCurrency(amount)
                bills.append(bill)
            }
        }
        if persistImmediately { persist() }
        return true
    }

    /// The interactive review is denominated in one explicitly reviewed currency.
    /// Commit the entire batch (including recurring bills) before reporting success.
    @discardableResult
    func saveReviewedSpoken(_ items: [SpokenPayment], cardID: Card.ID, reviewedCurrency: String) -> Bool {
        saveReviewedSpoken(items, cardID: cardID, reviewedCurrency: reviewedCurrency, ledgerGeneration: ledgerGeneration)
    }

    @discardableResult
    func saveReviewedSpoken(_ items: [SpokenPayment], cardID: Card.ID, reviewedCurrency: String, ledgerGeneration expectedGeneration: UUID) -> Bool {
        guard expectedGeneration == ledgerGeneration,
              let target = card(id: cardID), target.isActive,
              target.currencyCode == reviewedCurrency, !isWriteBlocked else {
            post(.paymentNeedsMatchingCard)
            return false
        }
        let prior = snapshot
        guard saveSpoken(items, cardID: cardID, persistImmediately: false) else { return false }
        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            return false
        }
        offerUndoForSpoken(since: prior)
        return true
    }

    private func offerUndoForSpoken(since prior: MoneySnapshot) {
        let oldPayments = Set(prior.payments.map(\.id))
        let oldBills = Set(prior.bills.map(\.id))
        let added = payments.filter { !oldPayments.contains($0.id) }
        let series = Set(bills.filter { !oldBills.contains($0.id) }.map(\.recurringID))
        guard let first = added.first else { return }
        offerUndo(added.count == 1 && series.isEmpty ? .saved(first) : .savedBatch(added, billSeries: series))
    }

    func nextDueDate(after date: Date, repeats: Bill.Repeat) -> Date {
        CycleRoller.nextDueDate(after: date, repeats: repeats, calendar: calendar)
    }

    /// Side-effect-free proposal for immediate Apple Pay confirmation.
    struct ApplePayProposal: Equatable, Sendable {
        let amount: Money
        let merchant: String
        let suggestedCategory: SpendCategory
        let suggestedCardID: Card.ID
        let suggestedCardName: String
        let captureDate: Date
        let isMaybeDuplicate: Bool
        let canConfirmImmediately: Bool
        let ledgerGeneration: UUID
    }

    enum ImmediateApplePayCommitResult: Equatable, Sendable {
        case committed(Payment.ID)
        case alreadyRecorded
        case ineligible
        case writeFailed
    }

    /// Computes a proposed Apple Pay expense without mutating store state.
    func proposeApplePayCapture(
        amount: Money,
        merchant: String,
        at captureDate: Date
    ) -> ApplePayProposal? {
        guard !isWriteBlocked, amount.minorUnits > 0 else { return nil }
        let matchingCurrencyCards = activeCards.filter { $0.currencyCode == amount.currencyCode }
        let matchingDefault = defaultCard.flatMap { $0.currencyCode == amount.currencyCode ? $0 : nil }
        let resolvedCard = matchingDefault
            ?? matchingCurrencyCards.first(where: \.isSpendable)
            ?? matchingCurrencyCards.first
            ?? defaultCard
        guard let card = resolvedCard else { return nil }

        let cleanedMerchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let category = MerchantRule.match(note: cleanedMerchant, kind: .moneyOut, rules: merchantRules)
            ?? SpokenPaymentParser.guessCategory(for: cleanedMerchant.lowercased())
        let duplicate = checkItems.contains {
            $0.amount == amount && ($0.merchant.caseInsensitiveCompare(cleanedMerchant) == .orderedSame || $0.source == .bankAlert)
                && calendar.isDate($0.date, inSameDayAs: captureDate)
        } || payments.contains {
            $0.amount == amount && $0.note.caseInsensitiveCompare(cleanedMerchant) == .orderedSame
                && calendar.isDate($0.date, inSameDayAs: captureDate)
        }
        let eligibleForImmediate = !sharing.isActive
            && card.isActive
            && card.currencyCode == amount.currencyCode
            && !duplicate

        return ApplePayProposal(
            amount: amount,
            merchant: cleanedMerchant,
            suggestedCategory: category,
            suggestedCardID: card.id,
            suggestedCardName: card.name,
            captureDate: captureDate,
            isMaybeDuplicate: duplicate,
            canConfirmImmediately: eligibleForImmediate,
            ledgerGeneration: ledgerGeneration
        )
    }

    /// Revalidates everything after an async confirmation prompt and commits exactly one
    /// expense via the existing durable `save(_:)` boundary without leaving a duplicate CheckItem.
    @discardableResult
    func commitImmediateApplePay(proposal: ApplePayProposal) -> ImmediateApplePayCommitResult {
        guard !isWriteBlocked, !sharing.isActive, proposal.amount.minorUnits > 0,
              proposal.ledgerGeneration == ledgerGeneration else {
            return .ineligible
        }
        guard let account = card(id: proposal.suggestedCardID),
              account.isActive,
              account.currencyCode == proposal.amount.currencyCode else {
            return .ineligible
        }
        let merchant = proposal.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let dedupWindow: TimeInterval = 5
        if payments.contains(where: {
            $0.kind == .moneyOut &&
            $0.amount == proposal.amount &&
            $0.cardID == account.id &&
            $0.note.caseInsensitiveCompare(merchant) == .orderedSame &&
            abs(proposal.captureDate.timeIntervalSince($0.date)) <= dedupWindow
        }) {
            return .alreadyRecorded
        }

        // The confirmation was for this specific eligible proposal. An intervening
        // matching bank alert or other expense requires explicit review instead.
        guard proposal.canConfirmImmediately else { return .ineligible }
        guard !checkItems.contains(where: {
            $0.amount == proposal.amount && calendar.isDate($0.date, inSameDayAs: proposal.captureDate)
                && ($0.source == .bankAlert || ($0.merchant.caseInsensitiveCompare(merchant) == .orderedSame
                    && ($0.source != .applePay || $0.suggestedCardID != account.id
                        || abs(proposal.captureDate.timeIntervalSince($0.date)) > dedupWindow)))
        }), !payments.contains(where: {
            $0.kind == .moneyOut && $0.amount == proposal.amount
                && $0.note.caseInsensitiveCompare(merchant) == .orderedSame
                && calendar.isDate($0.date, inSameDayAs: proposal.captureDate)
        }) else { return .ineligible }

        let rawPayment = Payment(
            kind: .moneyOut,
            amount: proposal.amount,
            category: proposal.suggestedCategory,
            cardID: account.id,
            note: merchant,
            date: proposal.captureDate
        )
        guard let validated = validatedPayment(rawPayment),
              allowsAnchoredPaymentChange(from: nil, to: validated) else { return .ineligible }

        let priorPayments = payments
        let priorPlan = plan
        let priorBills = bills
        let priorCheckItems = checkItems
        let priorDeletedPaymentIDs = deletedPaymentIDs

        payments.append(withPlanAmount(validated))
        refreshOpeningCash()
        if validated.date < plan.start { clampSetAsideToAvailable() }
        let consumed = checkItems.filter {
            $0.source == .applePay && $0.suggestedCardID == account.id &&
            $0.amount == proposal.amount &&
            $0.merchant.caseInsensitiveCompare(merchant) == .orderedSame &&
            abs(proposal.captureDate.timeIntervalSince($0.date)) <= dedupWindow
        }.map(\.id)
        let consumedIDs = Set(consumed)
        checkItems.removeAll { consumedIDs.contains($0.id) }
        retireCaptureIDs(consumed)

        do {
            try commitDurably()
            // Keep the existing immediate retry if the first widget write failed.
            // On success, publication itself skips the unchanged snapshot.
            publishWidgetSnapshot()
            return .committed(validated.id)
        } catch {
            payments = priorPayments
            plan = priorPlan
            bills = priorBills
            checkItems = priorCheckItems
            deletedPaymentIDs = priorDeletedPaymentIDs
            return .writeFailed
        }
    }

    /// Siri / Shortcuts: a payment caught from Apple Pay or a bank alert waits in the Check list.
    @discardableResult
    func catchPayment(
        amount: Money,
        merchant: String,
        source: CheckItem.Source = .applePay,
        cardLastFour: String? = nil,
        cardName: String? = nil,
        at captureDate: Date? = nil,
        persistImmediately: Bool = true,
        bankAlertEvidence: BankAlertEvidence? = nil
    ) -> Bool {
        refreshTransactionClock()
        let eventDate = captureDate ?? now
        guard !isWriteBlocked, amount.minorUnits > 0, eventDate.timeIntervalSinceReferenceDate.isFinite,
              bankAlertEvidence == nil || source == .bankAlert else { return false }
        let matchingCurrencyCards = activeCards.filter { $0.currencyCode == amount.currencyCode }
        let lastFourMatches = cardLastFour.map { suffix in
            matchingCurrencyCards.filter { $0.lastFour == suffix }
        } ?? []
        let matchingDefault = defaultCard.flatMap { $0.currencyCode == amount.currencyCode ? $0 : nil }
        let nameMatches = cardName.map { wanted in
            matchingCurrencyCards.filter {
                $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
        } ?? []

        let resolvedCard: Card?
        var needsCardSelection = false
        if lastFourMatches.count == 1 {
            resolvedCard = lastFourMatches[0]
        } else if nameMatches.count == 1 {
            resolvedCard = nameMatches[0]
        } else if source == .bankAlert {
            if let matchingDefault, matchingCurrencyCards.count == 1 {
                resolvedCard = matchingDefault
            } else if matchingCurrencyCards.count == 1 {
                resolvedCard = matchingCurrencyCards[0]
            } else if let candidate = matchingDefault ?? matchingCurrencyCards.first(where: \.isSpendable) ?? matchingCurrencyCards.first {
                // Multiple accounts share this currency and no unique last-4 matched:
                // require explicit account confirmation instead of silently guessing.
                resolvedCard = candidate
                needsCardSelection = true
            } else {
                resolvedCard = nil
            }
        } else {
            resolvedCard = matchingDefault
                ?? matchingCurrencyCards.first(where: \.isSpendable)
                ?? matchingCurrencyCards.first
                ?? defaultCard
        }
        guard let cardID = resolvedCard?.id else { return false }
        // Wallet named a card that Koppi cannot match: ask rather than guess.
        if cardName != nil, nameMatches.count != 1, lastFourMatches.count != 1, matchingCurrencyCards.count > 1 {
            needsCardSelection = true
        }
        // A supplied but unmatched/ambiguous suffix is positive evidence
        // against automatic routing, even when only one currency card exists.
        if (source == .bankAlert || source == .applePay), cardLastFour != nil, lastFourMatches.count != 1 {
            needsCardSelection = true
        }

        let merchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        // Wallet and Shortcuts automations can deliver the same event twice in quick succession.
        let dedupWindow: TimeInterval = source == .bankAlert ? 120 : 5
        // New parsed alerts always require review; merchant, amount, time
        // and unscoped references cannot establish transaction uniqueness.
        // Keep legacy non-parser/Wallet delivery behavior unchanged.
        if bankAlertEvidence == nil && checkItems.contains(where: {
            $0.source == source && $0.suggestedCardID == cardID &&
            ($0.needsCardSelection == true) == needsCardSelection && $0.amount == amount &&
            $0.merchant.caseInsensitiveCompare(merchant) == .orderedSame &&
            abs(eventDate.timeIntervalSince($0.date)) <= dedupWindow
        }) { return true }
        let category = MerchantRule.match(note: merchant, kind: .moneyOut, rules: merchantRules)
            ?? SpokenPaymentParser.guessCategory(for: merchant.lowercased())
        let duplicate = checkItems.contains {
            $0.amount == amount && ($0.merchant.caseInsensitiveCompare(merchant) == .orderedSame || source == .bankAlert || $0.source == .bankAlert)
                && calendar.isDate($0.date, inSameDayAs: eventDate)
        } || payments.contains {
            $0.addedBy == nil && $0.kind == .moneyOut && $0.amount == amount &&
                ($0.note.caseInsensitiveCompare(merchant) == .orderedSame || source == .bankAlert)
                && calendar.isDate($0.date, inSameDayAs: eventDate)
        }
        // Longer-lived reference matches remain advisory, even across
        // restart or confirmation. References may be reused or unscoped.
        let repeatedReference = bankAlertEvidence?.referenceDigest.map { digest in
            checkItems.contains {
                $0.source == .bankAlert && $0.suggestedCardID == cardID &&
                    $0.bankAlertEvidence?.referenceDigest == digest
            } || payments.contains {
                $0.addedBy == nil && $0.cardID == cardID &&
                    $0.bankAlertEvidence?.referenceDigest == digest
            }
        } ?? false
        checkItems.append(CheckItem(
            amount: amount,
            merchant: merchant,
            source: source,
            suggestedCategory: category,
            suggestedCardID: cardID,
            date: eventDate,
            isMaybeDuplicate: duplicate || repeatedReference,
            needsCardSelection: needsCardSelection ? true : nil,
            bankAlertEvidence: bankAlertEvidence
        ))
        if persistImmediately { persist() }
        return true
    }

    @discardableResult
    func addBill(_ bill: Bill) -> Bool {
        guard !isWriteBlocked, !bill.isInstallment, bill.amount.minorUnits > 0, let value = toPlanCurrency(bill.amount) else { return false }
        var bill = bill
        bill.planValuation = value
        let prior = bills
        let priorPlan = plan
        bills.append(bill)
        return commitBillMutation(prior: prior, priorPlan: priorPlan)
    }

    /// Create a finite expense schedule atomically. No account movement or
    /// extra debt is posted; only the actual settlement records spending.
    @discardableResult
    func addInstallments(_ template: Bill, count: Int, seriesID: UUID,
                         ledgerGeneration generation: UUID) -> Bool {
        guard !isWriteBlocked, !sharing.isActive, generation == ledgerGeneration,
              template.dueDate >= startOfToday,
              !bills.contains(where: { $0.recurringID == seriesID }),
              template.category.map({ categories(isIncome: false).contains($0) }) ?? true,
              var schedule = Bill.installmentSchedule(template: template, count: count,
                                                       seriesID: seriesID, calendar: calendar) else { return false }
        for index in schedule.indices {
            guard let valuation = toPlanCurrency(schedule[index].amount) else { return false }
            schedule[index].planValuation = valuation
        }
        let prior = bills
        let priorPlan = plan
        bills.append(contentsOf: schedule)
        return commitBillMutation(prior: prior, priorPlan: priorPlan)
    }

    /// Close only future unpaid occurrences. Overdue and paid records survive.
    func stopBillSeries(_ bill: Bill) -> Bool {
        guard !isWriteBlocked, bills.contains(where: { $0.recurringID == bill.recurringID && $0.seriesClosed != true }) else { return false }
        let prior = bills
        let priorPlan = plan
        let series = bill.recurringID
        bills.removeAll { $0.recurringID == series && !$0.isPaid && $0.dueDate >= startOfToday }
        for index in bills.indices where bills[index].recurringID == series {
            bills[index].seriesClosed = true
        }
        return commitBillMutation(prior: prior, priorPlan: priorPlan)
    }

    private func isOpenAndUpcoming(_ bill: Bill) -> Bool {
        !bill.isPaid && bill.dueDate >= startOfToday
    }

    /// Where an edit to this bill's schedule starts: the bill itself while it is
    /// still to come, else the next one that is. Never the date of a bill already
    /// paid or overdue: those stay, so it would be charged twice.
    func nextEditableDue(for bill: Bill) -> Date {
        // An explicitly selected upcoming occurrence defines the edit boundary.
        if isOpenAndUpcoming(bill) { return bill.dueDate }
        let series = bills.filter { $0.recurringID == bill.recurringID }
        if let next = series.filter(isOpenAndUpcoming).map(\.dueDate).min() { return next }
        let horizon = calendar.date(byAdding: .day, value: 1, to: max(startOfToday, series.map(\.dueDate).max() ?? bill.dueDate)) ?? startOfToday
        let expanded = CycleRoller.materialize(series.isEmpty ? [bill] : series, before: horizon, calendar: calendar)
        return expanded.filter(isOpenAndUpcoming).map(\.dueDate).min() ?? startOfToday
    }

    /// Schedule changes take effect prospectively, never editing historical debt.
    /// Bills due before the one edited keep what they were.
    func replaceBillSeries(_ old: Bill, with replacement: Bill) -> Bool {
        guard !isWriteBlocked, !old.isInstallment, !replacement.isInstallment,
              !bills.contains(where: { $0.recurringID == old.recurringID && $0.isInstallment }),
              replacement.amount.minorUnits > 0,
              let value = toPlanCurrency(replacement.amount),
              replacement.dueDate >= startOfToday,
              bills.contains(where: { $0.recurringID == old.recurringID && $0.seriesClosed != true }) else { return false }
        let prior = bills
        let priorPlan = plan
        let series = old.recurringID
        let editedDue = nextEditableDue(for: old)
        let edited = bills.first { $0.recurringID == series && $0.dueDate == editedDue }
        let cutoff = calendar.startOfDay(for: editedDue)
        bills.removeAll { $0.recurringID == series && isOpenAndUpcoming($0) && $0.dueDate >= cutoff }
        for index in bills.indices where bills[index].recurringID == series {
            bills[index].seriesClosed = true
        }
        var replacement = replacement
        replacement.planValuation = value
        if replacement.category == nil {
            replacement.category = old.category
            replacement.systemImage = old.systemImage
        }
        // Same schedule: keep its anchor, so rent on the 31st edited in February
        // doesn't become rent on the 28th.
        if let edited, edited.repeats == replacement.repeats,
           calendar.isDate(edited.dueDate, inSameDayAs: replacement.dueDate) {
            replacement.scheduleAnchor = edited.scheduleAnchor
            replacement.occurrenceIndex = edited.occurrenceIndex
        }
        let paidDays = Set(prior.filter { $0.recurringID == series && $0.isPaid }.map { calendar.startOfDay(for: $0.dueDate) })
        if old.isSubscription == true, replacement.isSubscription == true {
            replacement.subscriptionLineageID = old.subscriptionIdentity
        }
        replacement.seriesID = replacement.recurringID
        replacement.scheduleAnchor = replacement.scheduleAnchor ?? replacement.dueDate
        replacement.occurrenceIndex = replacement.occurrenceIndex ?? 0
        let horizon = max(plan.end, paidDays.max() ?? plan.end)
        let generated = CycleRoller.materialize([replacement], before: horizon, calendar: calendar, skippingPaidDays: [replacement.recurringID: paidDays])
        let remaining = generated.filter { !paidDays.contains(calendar.startOfDay(for: $0.dueDate)) }
        guard !remaining.isEmpty else { bills = prior; return false }
        bills.append(contentsOf: remaining)
        return commitBillMutation(prior: prior, priorPlan: priorPlan)
    }

    // MARK: Check list

    /// Advisory candidates only. Same merchant and amount within three civil
    /// days can be a repeated purchase; only an explicit choice resolves it.
    func recordedCaptureCandidates(_ item: CheckItem) -> [Payment] {
        guard !isWriteBlocked, !sharing.isActive, checkItems.contains(item),
              item.amount.minorUnits > 0, item.date.timeIntervalSinceReferenceDate.isFinite,
              item.source == .bankAlert || item.source == .applePay else { return [] }
        let merchant = MerchantRule.normalized(item.merchant)
        let day = calendar.startOfDay(for: item.date)
        guard let lower = calendar.date(byAdding: .day, value: -3, to: day),
              let upper = calendar.date(byAdding: .day, value: 4, to: day) else { return [] }
        let candidates = payments.filter { payment in
            guard payment.id != item.id, payment.addedBy == nil, payment.kind == .moneyOut,
                  payment.amount == item.amount, payment.date >= lower, payment.date < upper,
                  let account = card(id: payment.cardID), account.currencyCode == item.amount.currencyCode,
                  item.needsCardSelection == true || payment.cardID == item.suggestedCardID else { return false }
            let referenceMatches = item.bankAlertEvidence?.referenceDigest.map {
                payment.bankAlertEvidence?.referenceDigest == $0
            } ?? false
            let merchantMatches = !merchant.isEmpty && MerchantRule.normalized(payment.note) == merchant
            // A bank alert without a parsed merchant may still be compared
            // manually, but only on the same day and selected account.
            let sameDay = calendar.isDate(payment.date, inSameDayAs: item.date)
            return referenceMatches || merchantMatches || (sameDay && payment.cardID == item.suggestedCardID)
        }
        let counts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        return candidates.filter { counts[$0.id] == 1 }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// Resolve a capture against one exact saved transaction. No new expense,
    /// no changes to amount, date, account, allocation or bank identity.
    /// Unscoped alert evidence is only an advisory hint.
    @discardableResult
    func resolveRecordedCapture(_ item: CheckItem, matching expected: Payment, generation: UUID) -> Bool {
        guard generation == ledgerGeneration, !isWriteBlocked, !sharing.isActive,
              checkItems.contains(item), recordedCaptureCandidates(item).contains(expected),
              let index = payments.firstIndex(where: { $0.id == expected.id }),
              payments[index] == expected, !deletedPaymentIDs.contains(item.id),
              !payments.contains(where: { $0.id == item.id }) else { return false }
        var updated = expected
        if updated.bankAlertEvidence == nil, item.source == .bankAlert {
            updated.bankAlertEvidence = item.bankAlertEvidence
        }
        let prior = snapshot
        payments[index] = updated
        checkItems.removeAll { $0.id == item.id }
        // A stale draft of the consumed capture must not later log it again.
        retireCaptureIDs([item.id])
        do {
            try commitPaymentChanges(restoring: prior)
            if lastChange?.payment.id == expected.id { clearUndo() }
            return true
        } catch { return false }
    }

    @discardableResult
    func confirm(_ item: CheckItem) -> Bool {
        guard !isWriteBlocked,
              let current = checkItems.first(where: { $0.id == item.id }),
              current == item, current.date.timeIntervalSinceReferenceDate.isFinite,
              current.needsCardSelection != true, !deletedPaymentIDs.contains(current.id) else { return false }
        if !payments.contains(where: { $0.id == current.id }) {
            guard current.amount.minorUnits > 0,
                  let account = card(id: current.suggestedCardID), account.isActive,
                  account.currencyCode == current.amount.currencyCode else { return false }
        }
        return commitChecklistItems([current], skipped: 0).updated == 1
    }

    @discardableResult
    func reject(_ item: CheckItem) -> Bool {
        guard !isWriteBlocked, checkItems.contains(item) else { return false }
        let prior = snapshot
        checkItems.removeAll { $0.id == item.id }
        // A dismissed capture is not a transaction. Retire its UUID unless
        // a reviewed save already used that UUID for an actual payment.
        retireCaptureIDs([item.id])
        do {
            try commitPaymentChanges(restoring: prior)
            return true
        } catch { return false }
    }

    /// Also used when an account is removed or the immediate-review prototype
    /// consumes pending captures. Existing ledger UUIDs must remain live.
    func retireCaptureIDs(_ ids: [UUID]) {
        var retired = Set(deletedPaymentIDs)
        let live = Set(payments.map(\.id))
        for id in ids where !live.contains(id) && retired.insert(id).inserted {
            deletedPaymentIDs.append(id)
        }
    }

    func captureRequiresAccountReview(_ item: CheckItem) -> Bool {
        guard item.needsCardSelection != true,
              let account = card(id: item.suggestedCardID), account.isActive,
              account.currencyCode == item.amount.currencyCode else { return true }
        return false
    }

    var checkReviewGroups: CheckReviewGroups {
        CheckReviewGroups(items: checkItems,
                          accountReviewIDs: Set(checkItems.filter { captureRequiresAccountReview($0) }.map(\.id)),
                          bulkConfirmableIDs: Set(bulkConfirmableCheckItems.map(\.id)))
    }

    /// Keep a capture that didn't say which card paid, on the one the user chose.
    @discardableResult
    func confirm(_ item: CheckItem, on cardID: Card.ID) -> Bool {
        guard !isWriteBlocked, let index = checkItems.firstIndex(of: item) else { return false }
        var chosen = item
        chosen.suggestedCardID = cardID
        chosen.needsCardSelection = false
        checkItems[index] = chosen
        if confirm(chosen) { return true }
        if let current = checkItems.firstIndex(of: chosen) { checkItems[current] = item }
        return false
    }

    /// Something that looks like this capture is already saved or waiting.
    func mayAlreadyBeRecorded(_ item: CheckItem) -> Bool {
        if item.isMaybeDuplicate || !recordedCaptureCandidates(item).isEmpty { return true }
        func matches(_ cardID: Card.ID, _ amount: Money, _ date: Date) -> Bool {
            cardID == item.suggestedCardID && amount == item.amount && calendar.isDate(date, inSameDayAs: item.date)
        }
        return payments.contains { $0.kind == .moneyOut && matches($0.cardID, $0.amount, $0.date) }
            || checkItems.contains { $0.id != item.id && matches($0.suggestedCardID, $0.amount, $0.date) }
    }

    /// Side-effect-free eligibility shared by the button and the actual mutation.
    var bulkConfirmableCheckItems: [CheckItem] {
        guard !isWriteBlocked else { return [] }
        struct Overlap: Hashable {
            let cardID: UUID
            let amount: Money
            let day: Date
        }
        func key(cardID: UUID, amount: Money, date: Date) -> Overlap? {
            guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            return Overlap(cardID: cardID, amount: amount, day: calendar.startOfDay(for: date))
        }
        // Re-evaluate after any manual entry, receipt, or statement import.
        // A possible duplicate is not evidence of a copy: defer both entries
        // to individual review instead of suppressing either payment.
        let recorded = Set(payments.filter { $0.kind == .moneyOut }.compactMap {
            key(cardID: $0.cardID, amount: $0.amount, date: $0.date)
        })
        var pending: [Overlap: Int] = [:]
        for item in checkItems {
            if let k = key(cardID: item.suggestedCardID, amount: item.amount, date: item.date) {
                pending[k, default: 0] += 1
            }
        }
        let deleted = Set(deletedPaymentIDs)
        return checkItems.filter { item in
            guard item.source != .bankAlert, !item.isMaybeDuplicate, !deleted.contains(item.id),
                  item.needsCardSelection != true, item.amount.minorUnits > 0,
                  let account = card(id: item.suggestedCardID), account.isActive,
                  account.currencyCode == item.amount.currencyCode,
                  !protectsBalanceHistory(cardID: account.id, date: item.date),
                  let k = key(cardID: item.suggestedCardID, amount: item.amount, date: item.date),
                  pending[k] == 1, !recorded.contains(k) else { return false }
            return true
        }
    }

    /// Confirm the eligible batch in one durable write, or leave the inbox and ledger intact.
    @discardableResult
    func confirmAll() -> BulkEditOutcome {
        guard !isWriteBlocked else {
            return BulkEditOutcome(updated: 0, skipped: checkItems.count, failed: true)
        }
        let items = bulkConfirmableCheckItems
        let skipped = checkItems.count - items.count
        guard !items.isEmpty else {
            return BulkEditOutcome(updated: 0, skipped: skipped, failed: false)
        }

        return commitChecklistItems(items, skipped: skipped)
    }

    private func commitChecklistItems(_ items: [CheckItem], skipped: Int) -> BulkEditOutcome {
        let deletedIDs = Set(deletedPaymentIDs)
        let existingIDs = Set(payments.map(\.id))
        guard items.allSatisfy({ !deletedIDs.contains($0.id) &&
            (existingIDs.contains($0.id) || allowsAnchoredPaymentChange(from: nil, to: $0.asPayment)) }) else {
            return BulkEditOutcome(updated: 0, skipped: skipped + items.count, failed: false)
        }
        let priorPayments = payments
        let priorItems = checkItems
        let priorBills = bills
        let priorPlan = plan
        var confirmed = Set<UUID>()
        var existing = Set(payments.map(\.id))
        var touchedPreCycle = false
        for item in items {
            let payment = item.asPayment
            if existing.insert(payment.id).inserted {
                payments.append(withPlanAmount(payment))
                if payment.date < plan.start { touchedPreCycle = true }
            }
            confirmed.insert(item.id)
        }
        checkItems.removeAll { confirmed.contains($0.id) }
        if touchedPreCycle {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        // In-memory previews and fixtures follow the same derived-state rules.
        if writer == nil {
            persist()
            return BulkEditOutcome(updated: confirmed.count, skipped: skipped, failed: false)
        }
        do {
            try commitDurably()
            return BulkEditOutcome(updated: confirmed.count, skipped: skipped, failed: false)
        } catch {
            payments = priorPayments
            checkItems = priorItems
            bills = priorBills
            plan = priorPlan
            return BulkEditOutcome(updated: 0, skipped: skipped, failed: true)
        }
    }

    /// After "Fix it", drop the item if the edited payment was saved.
    @discardableResult
    func resolveIfSaved(_ item: CheckItem) -> Bool {
        guard payments.contains(where: { $0.id == item.id }) else { return true }
        return reject(item)
    }
}
