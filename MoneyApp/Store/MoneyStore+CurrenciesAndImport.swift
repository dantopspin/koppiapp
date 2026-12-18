import Foundation

/// Main-actor flight identity prevents an obsolete completion from clearing or
/// applying into a replacement request, even within the same ledger generation.
@MainActor
final class CurrentRateRefreshFlight {
    let generation: UUID
    var task: Task<Void, Never>?
    var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(generation: UUID) { self.generation = generation }

    func finish(_ result: Bool) {
        task = nil
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume(returning: result) }
    }
}

extension MoneyStore {
    // MARK: Currencies

    /// Today's rate for combined totals. Same currency passes through.
    func toPlanCurrency(_ money: Money) -> Money? {
        money.currencyCode == currencyCode ? money : rates?.convert(money, to: currencyCode)
    }

    /// Fixes the plan-currency amount at the rate appropriate to the payment's date.
    /// Preserves any already-frozen `planRate` so historical valuations are never silently revalued.
    /// Past dates without a frozen rate remain pending unless a dated historical rate is available.
    func withPlanAmount(_ payment: Payment, historicalCache: [String: RateTable]? = nil) -> Payment {
        var payment = payment
        guard payment.amount.currencyCode != currencyCode else {
            payment.planAmount = payment.amount
            payment.planRate = nil
            payment.historicalFX = nil
            payment.historicalFXPending = nil
            return payment
        }
        let isPastDay = !calendar.isDate(payment.date, inSameDayAs: now) && payment.date < now
        let resolvedRate: Decimal?
        if let frozen = payment.planRate {
            resolvedRate = frozen
        } else if isPastDay {
            let quote = ExchangeRateService.historicalQuote(
                for: payment.date, from: payment.amount.currencyCode, to: currencyCode,
                calendar: calendar, cache: historicalCache ?? ExchangeRateService.loadHistoricalCache()
            )
            resolvedRate = quote?.rate
            payment.historicalFX = quote?.evidence(from: payment.amount.currencyCode, to: currencyCode)
        } else {
            payment.historicalFX = nil
            resolvedRate = rates?.rate(from: payment.amount.currencyCode, to: currencyCode)
        }
        if let rate = resolvedRate,
           !rate.isNaN, rate > 0,
           let converted = Money.checked(major: payment.amount.decimalValue * rate, currencyCode: currencyCode) {
            payment.planRate = rate
            payment.planAmount = converted
            payment.historicalFXPending = nil
        } else {
            payment.planRate = nil
            payment.planAmount = .zero(currencyCode)
            payment.historicalFX = nil
            payment.historicalFXPending = isPastDay ? true : nil
        }
        return payment
    }

    /// Resolves a date-appropriate historical rate asynchronously (cache first, then ECB Frankfurter)
    /// without fabricating rates or modifying existing payments.
    func resolveHistoricalRate(for date: Date, from: String, to: String) async -> Decimal? {
        if from == to { return 1 }
        if let cached = ExchangeRateService.cachedHistoricalRate(for: date, from: from, to: to, calendar: calendar) {
            return cached
        }
        if let fetched = await ExchangeRateService.fetchHistorical(for: date, calendar: calendar),
           let rate = fetched.rate(from: from, to: to) {
            return rate
        }
        // Do not substitute the present rate for a historical observation.
        return date < startOfToday ? nil : rates?.rate(from: from, to: to)
    }

    /// Rates matter only when some money isn't in the plan's currency.
    var needsRates: Bool {
        pendingConversionCount > 0 || cards.contains { $0.currencyCode != currencyCode } || bills.contains { !$0.isPaid && $0.amount.currencyCode != currencyCode }
    }

    /// Unpaid bills this cycle that can't be counted until rates arrive.
    var pendingBillCount: Int {
        bills.count { !$0.isPaid && $0.dueDate < plan.end && $0.isValuationPending(planCurrency: currencyCode) }
    }

    /// Values bills saved before valuations existed, with the rates already here.
    @discardableResult
    func valueBills() -> Bool {
        var changed = false
        for index in bills.indices where bills[index].isValuationPending(planCurrency: currencyCode) {
            guard let value = toPlanCurrency(bills[index].amount) else { continue }
            bills[index].planValuation = value
            changed = true
        }
        return changed
    }

    var pendingConversionCount: Int {
        let (payments, plan) = (self.payments, self.plan)
        if let cached = pendingConversionCountCache, cached.paymentsRevision == paymentsRevision,
           cached.currency == plan.currencyCode { return cached.value }
        readModelBuildCounts.pendingConversions &+= 1
        let count = payments.count { $0.isConversionPending(planCurrency: plan.currencyCode) }
        pendingConversionCountCache = (paymentsRevision, plan.currencyCode, count)
        return count
    }

    @discardableResult
    func repairPendingPayments() -> Bool {
        guard !isWriteBlocked, pendingConversionCount > 0 else { return false }
        let cache = ExchangeRateService.loadHistoricalCache()
        var changed = false
        for index in payments.indices where payments[index].isConversionPending(planCurrency: currencyCode) {
            let updated = withPlanAmount(payments[index], historicalCache: cache)
            if updated != payments[index] {
                payments[index] = updated
                changed = true
            }
        }
        return changed
    }

    /// Explicit, bounded historical recovery. Requests contain only dates and
    /// provider base currency, never merchant, amount, account or bank details.
    var pendingHistoricalConversionCount: Int {
        payments.count { $0.addedBy == nil && $0.date < startOfToday &&
            $0.isConversionPending(planCurrency: currencyCode) }
    }

    @discardableResult
    func recoverHistoricalConversions(
        fetch: (Date, Calendar) async -> RateTable? = { date, calendar in
            await ExchangeRateService.fetchHistorical(for: date, calendar: calendar)
        }
    ) async -> Int {
        guard !isWriteBlocked, !sharing.isActive, historicalRecoveryOperation == nil else { return 0 }
        let operation = UUID()
        historicalRecoveryOperation = operation
        defer {
            if historicalRecoveryOperation == operation { historicalRecoveryOperation = nil }
        }
        let generation = ledgerGeneration
        let target = currencyCode
        let capturedCalendar = calendar
        let candidates = payments.filter { $0.addedBy == nil && $0.date < startOfToday &&
            $0.isConversionPending(planCurrency: target) }
        let grouped = Dictionary(grouping: candidates, by: { capturedCalendar.startOfDay(for: $0.date) })
        let sortedDays = grouped.keys.sorted(by: >)
        let cursor = historicalRecoveryCursor
        let offset: Int
        if let cursor, cursor.currency == target, cursor.calendar == capturedCalendar {
            offset = sortedDays.firstIndex { $0 < cursor.day } ?? 0
        } else {
            offset = 0
        }
        let days = (Array(sortedDays.dropFirst(offset)) + Array(sortedDays.prefix(offset))).prefix(8)
        var updates: [UUID: Payment] = [:]
        var expected: [UUID: Payment] = [:]
        var tried = 0, gotTable = 0, noQuote = 0, rejected = 0
        let counts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        for day in days {
            guard !Task.isCancelled, generation == ledgerGeneration, target == currencyCode,
                  calendar == capturedCalendar, !isWriteBlocked, !sharing.isActive else { return 0 }
            let rows = (grouped[day] ?? []).filter { counts[$0.id] == 1 }
            guard !rows.isEmpty else { continue }
            tried += 1
            let table = await fetch(day, capturedCalendar)
            guard !Task.isCancelled, generation == ledgerGeneration, target == currencyCode,
                  calendar == capturedCalendar, !isWriteBlocked, !sharing.isActive else { return 0 }
            // Advance on failures too, but wrap around on subsequent requests.
            historicalRecoveryCursor = (day, target, capturedCalendar)
            guard let table, table.isValid(at: .now) else { continue }
            gotTable += 1
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = .gmt
            let publication = ExchangeRateService.dayKey(for: table.updatedAt, calendar: utc)
            let cache = [publication: table]
            for old in rows {
                guard let quote = ExchangeRateService.historicalQuote(for: old.date, from: old.amount.currencyCode,
                    to: target, calendar: capturedCalendar, cache: cache) else { noQuote += 1; continue }
                var updated = old
                updated.planRate = quote.rate
                updated.historicalFX = quote.evidence(from: old.amount.currencyCode, to: target, providerConfirmed: true)
                updated = withPlanAmount(updated, historicalCache: [:])
                guard updated.planRate != nil, updated.hasValidHistoricalFX else { rejected += 1; continue }
                updates[old.id] = updated
                expected[old.id] = old
            }
        }
        guard !Task.isCancelled, generation == ledgerGeneration, target == currencyCode,
              calendar == capturedCalendar, !isWriteBlocked, !sharing.isActive else { return 0 }
        let prior = snapshot
        let liveCounts = Dictionary(grouping: payments, by: \.id).mapValues(\.count)
        var repaired = 0
        for index in payments.indices {
            let old = payments[index]
            guard liveCounts[old.id] == 1, expected[old.id] == old, let updated = updates[old.id] else { continue }
            payments[index] = updated
            repaired += 1
        }
        historicalRecoveryLog = "days \(tried), rate tables \(gotTable), no quote \(noQuote), rejected \(rejected), filled \(repaired)"
        guard repaired > 0 else { return 0 }
        do {
            try commitPaymentChanges(restoring: prior)
            return repaired
        } catch {
            historicalRecoveryLog += ", save failed: \(error.localizedDescription)"
            return 0
        }
    }

    /// Gets fresh rates (at most every 12 hours) and converts any payments that were waiting.
    /// Each caller can cancel independently; the last waiter cancels the shared worker.
    @discardableResult
    func refreshRates(force: Bool = false,
                      fetch: @escaping @MainActor () async throws -> RateTable = { try await ExchangeRateService.fetch() }) async -> Bool {
        guard !isWriteBlocked, !Task.isCancelled else { return false }
        let active: CurrentRateRefreshFlight
        if let currentRateRefreshFlight {
            active = currentRateRefreshFlight
        } else {
            let instant = refreshLiveClock()
            let updatedBills = valueBills()
            if !force, let rates, rates.isValid(at: instant), !rates.isStale(at: instant) {
                if repairPendingPayments() || updatedBills { persist() }
                return true
            }
            if updatedBills { persist() }
            active = CurrentRateRefreshFlight(generation: ledgerGeneration)
            currentRateRefreshFlight = active
            isRefreshingExchangeRates = true
        }

        let waiter = UUID()
        let result: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, currentRateRefreshFlight === active else {
                    continuation.resume(returning: false)
                    if active.waiters.isEmpty, currentRateRefreshFlight === active {
                        currentRateRefreshFlight = nil
                        isRefreshingExchangeRates = false
                        active.task?.cancel()
                    }
                    return
                }
                active.waiters[waiter] = continuation
                if active.task == nil {
                    active.task = Task { @MainActor [weak self] in
                        let result = await self?.performCurrentRateRefresh(flight: active, fetch: fetch) ?? false
                        if let self, self.currentRateRefreshFlight === active {
                            self.currentRateRefreshFlight = nil
                            self.isRefreshingExchangeRates = false
                        }
                        active.finish(result)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let continuation = active.waiters.removeValue(forKey: waiter) else { return }
                if active.waiters.isEmpty {
                    active.task?.cancel()
                    if let self, self.currentRateRefreshFlight === active {
                        self.currentRateRefreshFlight = nil
                        self.isRefreshingExchangeRates = false
                    }
                }
                continuation.resume(returning: false)
            }
        }
        return !Task.isCancelled && result
    }

    private func performCurrentRateRefresh(flight: CurrentRateRefreshFlight, fetch: @MainActor () async throws -> RateTable) async -> Bool {
        guard currentRateRefreshFlight === flight, ledgerGeneration == flight.generation,
              !isWriteBlocked, !Task.isCancelled else { return false }
        let fresh: RateTable
        do {
            fresh = try await fetch()
            try Task.checkCancellation()
        } catch {
            if !(error is CancellationError), !Task.isCancelled,
               currentRateRefreshFlight === flight, ledgerGeneration == flight.generation {
                exchangeRateRefreshFailed = true
            }
            return false
        }
        guard currentRateRefreshFlight === flight, ledgerGeneration == flight.generation,
              !Task.isCancelled else { return false }
        guard !isWriteBlocked, fresh.isValid(at: refreshLiveClock()),
              rates.map({ fresh.updatedAt >= $0.updatedAt }) ?? true else {
            exchangeRateRefreshFailed = true
            return false
        }
        exchangeRateRefreshFailed = false
        rates = fresh
        let repairedBills = valueBills()
        let repairPayments = repairPendingPayments()
        let refreshCash = cards.contains { $0.isActive && $0.isSpendable && $0.currencyCode != currencyCode }
            && !(sharing.isActive && !sharing.isOwner)
        if refreshCash {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        if repairPayments || repairedBills || refreshCash { persist() }
        return true
    }

    // MARK: Import

    /// Adds imported payments to a card, skipping ones that look like copies
    /// (same day, amount and note). Returns additions plus explicitly reviewed
    /// provenance-only links. Without explicit link choices, returns additions only.
    @discardableResult
    func importPayments(_ rows: [ImportedRow], into cardID: Card.ID, statementRates: ExchangeRateService.StatementRates? = nil, preserveBalance: Bool = false,
                        review: ImportReview? = nil, choices: [UUID: ImportReview.Choice] = [:],
                        excludedRowIDs: Set<UUID> = [], statementReview: StatementMatchReview.Snapshot? = nil,
                        statementChoices: [UUID: StatementMatchReview.Choice] = [:],
                        restoringDeletedRows: Set<UUID> = []) -> Int {
        refreshTransactionClock()
        // Rows are read in the card's own currency: a statement from a dollar card
        // holds dollars, whatever the plan is in. Stamping the plan's currency on
        // them corrupts the card's balance and misreads the decimals.
        guard !isWriteBlocked, let targetCard = card(id: cardID), targetCard.isActive else { post(.paymentNeedsMatchingCard); return 0 }
        let code = targetCard.currencyCode
        let today = startOfToday
        // A file that names its own currency is read in that currency, so a row
        // in another one can't go on this card without mixing two currencies
        // into one balance. `importable(_:onto:)` is what the sheet counts.
        let batch: ExchangeRateService.StatementRates?
        if code == currencyCode {
            batch = nil
        } else if let statementRates, statementRates.source == code, statementRates.target == currencyCode,
                  statementRates.calendar == calendar {
            batch = statementRates
        } else {
            batch = ExchangeRateService.StatementRates(rows: rows, source: code, target: currencyCode, calendar: calendar)
        }
        var additions: [Payment] = []
        let classification = classifyImportRows(rows, currencyCode: code, cardID: cardID)
        guard classification.conflictIDs.isEmpty, classification.lifecycleBlockedIDs.isEmpty else { return 0 }
        guard restoringDeletedRows.isSubset(of: classification.deletedIDs),
              restoringDeletedRows.isEmpty || (statementReview != nil && !sharing.isActive) else { return 0 }
        let newIDs = Set(classification.newRows.map(\.id))
        var fresh = rows.filter { newIDs.contains($0.id) || restoringDeletedRows.contains($0.id) }
        let selectedRestoreIdentities = Set(fresh.filter { restoringDeletedRows.contains($0.id) }
            .compactMap { $0.statementProvenance?.identity })
        var linkedPayments: [Payment] = []
        // Apply explicit review decisions only after occurrence-based deduplication.
        // Filtering earlier could change which repeated exact row is consumed.
        if let statementReview {
            let current = StatementMatchReview.snapshot(rows: fresh, payments: payments,
                cardID: cardID, currency: code, calendar: calendar)
            guard current == statementReview, excludedRowIDs.isEmpty,
                  let assignments = current.linkAssignments(statementChoices) else { return 0 }
            if !assignments.isEmpty {
                // Do not modify a shared ledger or a remote participant's payment.
                guard !sharing.isActive else { return 0 }
                let byID = Dictionary(payments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for row in fresh {
                    guard let target = assignments[row.id] else { continue }
                    guard var payment = byID[target], let provenance = row.statementProvenance,
                          payment.attachStatementEvidence(provenance) else { return 0 }
                    linkedPayments.append(payment)
                }
                guard linkedPayments.count == assignments.count else { return 0 }
            }
            fresh.removeAll { statementChoices[$0.id]?.excludesAddition == true }
        } else {
            // Legacy programmatic imports can proceed without a review, but
            // cannot discard a possible match using an unbound row ID.
            guard excludedRowIDs.isEmpty, statementChoices.isEmpty else { return 0 }
        }
        var revised: [BalanceAdjustment]?
        if !preserveBalance, review != nil || targetCard.balanceAdjustments?.isEmpty == false {
            guard let balance = availableBalance(of: targetCard) else { return 0 }
            let current = ImportReview(card: targetCard, balance: balance,
                planCurrency: currencyCode, rows: fresh, calendar: calendar, cutoff: effectiveDateCutoff)
            if !current.overlaps.isEmpty || review != nil {
                guard review == current, let resolution = current.resolve(choices) else { return 0 }
                fresh = resolution.additions
                if resolution.adjustments != current.corrections {
                    guard !sharing.isActive else { return 0 }
                    revised = resolution.adjustments
                }
            }
        }
        let incomeCategories = Set(categories(isIncome: true))
        let expenseCategories = Set(categories(isIncome: false))
        for row in fresh {
            let money = Money(minorUnits: row.minorUnits, currencyCode: code)
            let kind: Payment.Kind = row.isMoneyIn ? .moneyIn : .moneyOut
            let ruleCategory = MerchantRule.match(note: row.note, kind: kind, rules: merchantRules)
            let candidateCategory = ruleCategory ?? row.category
            let allowedCategories = kind == .moneyIn ? incomeCategories : expenseCategories
            var payment = Payment(
                kind: kind,
                amount: money,
                category: allowedCategories.contains(candidateCategory) ? candidateCategory : (kind == .moneyIn ? .income : .other),
                cardID: cardID,
                note: row.note,
                date: row.date
            )
            payment.statementProvenance = row.statementProvenance
            if row.date < today, let quote = batch?.quote(on: row.date) {
                payment.planRate = quote.rate
                payment.historicalFX = quote.evidence(from: code, to: currencyCode)
            }
            // The batch has already checked the historical cache, including misses.
            additions.append(withPlanAmount(payment, historicalCache: [:]))
        }
        guard !additions.isEmpty || !linkedPayments.isEmpty else { return 0 }
        do {
            try commitImportedPayments(additions, preservingBalanceOf: preserveBalance && !additions.isEmpty ? cardID : nil,
                                       revisedAdjustments: revised, linkedPayments: linkedPayments,
                                       restoringDeletedIdentities: selectedRestoreIdentities.intersection(
                                        (additions + linkedPayments).flatMap(\.statementIdentities)))
            return additions.count + linkedPayments.count
        } catch {
            saveError = error.localizedDescription
            return 0
        }
    }

    /// Consume one existing occurrence per matching statement row. Repeated
    /// identical purchases in the same file remain distinct.
    func newImportRows(_ rows: [ImportedRow], currencyCode code: String, cardID: Card.ID?) -> [ImportedRow] {
        classifyImportRows(rows, currencyCode: code, cardID: cardID).newRows
    }

    func classifyImportRows(_ rows: [ImportedRow], currencyCode code: String, cardID: Card.ID?) -> StatementDeduplication.Result {
        StatementDeduplication.classify(rows, payments: payments, currency: code, cardID: cardID, calendar: calendar,
                                        deletedIdentities: Set(deletedStatementIdentities))
    }

    /// Whether a row belongs on a card in `code`. A row with no currency of its
    /// own takes the card's; one that names a different currency does not fit.
    func importable(_ row: ImportedRow, onto code: String) -> Bool {
        guard let rowCode = row.currencyCode, !rowCode.isEmpty else { return true }
        return rowCode.caseInsensitiveCompare(code) == .orderedSame
    }

    /// `cardID` narrows the match: the same amount and note on a different card
    /// is a second real payment, not a re-import of the first.
    func isLikelyCopy(_ row: ImportedRow, currencyCode code: String? = nil, cardID: Card.ID? = nil) -> Bool {
        let code = code ?? currencyCode
        return payments.contains { payment in
            calendar.isDate(payment.date, inSameDayAs: row.date)
                && (cardID == nil || payment.cardID == cardID)
                && payment.kind == (row.isMoneyIn ? .moneyIn : .moneyOut)
                && payment.amount.currencyCode == code
                && payment.amount.minorUnits == row.minorUnits
                && payment.note.localizedCaseInsensitiveCompare(row.note) == .orderedSame
        }
    }
}
