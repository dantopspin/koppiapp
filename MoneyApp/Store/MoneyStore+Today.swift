import Foundation

/// What Today shows beyond the daily number: Log again, the stack's cards and the bills.
extension MoneyStore {
    /// A bounded sample keeps the dashboard independent of total history size.
    /// Require activity since the last check, even after the weekly cooldown.
    func balanceCheckCandidate(after lastCheck: Date?, candidates: [Card]? = nil, checks: [String: Double] = [:]) -> Card? {
        guard !isWriteBlocked, !sharing.isActive,
              let start = calendar.date(byAdding: .day, value: -14, to: now),
              let cooldown = calendar.date(byAdding: .day, value: -7, to: now) else { return nil }
        if let lastCheck, lastCheck > cooldown, lastCheck <= now { return nil }
        let since = lastCheck.flatMap { $0 <= now ? max(start, $0) : nil } ?? start
        var counts: [Card.ID: Int] = [:]
        for payment in payments.suffix(50) where payment.date > since && payment.date <= now {
            if !checks.isEmpty, let stamp = checks[checkKey(payment.cardID)],
               stamp <= now.timeIntervalSince1970, payment.date.timeIntervalSince1970 <= stamp { continue }
            counts[payment.cardID, default: 0] += 1
        }
        let eligible = (candidates ?? quickLogCards).filter { card in
            availableBalance(of: card) != nil && counts[card.id, default: 0] >= 5 &&
            !(card.balanceAdjustments ?? []).contains { $0.date > cooldown && $0.date <= now }
        }
        return eligible.first { $0.id == defaultCardID } ?? eligible.first
    }

    /// One pass per ledger revision, including transfers on both accounts.
    func checkActivity() -> [Card.ID: Date] {
        let (payments, now) = (self.payments, self.now)
        // Clock ticks and unrelated edits don't affect this index. A future
        // payment becoming current, a clock rewind or a ledger edit does.
        if let cache = checkActivityCache, cache.paymentsRevision == paymentsRevision,
           now >= cache.from, cache.until.map({ now < $0 }) ?? true { return cache.dates }
        var dates: [Card.ID: Date] = [:]
        var next: Date?
        for item in payments {
            if item.date > now {
                next = min(next ?? item.date, item.date)
                continue
            }
            dates[item.cardID] = max(dates[item.cardID] ?? .distantPast, item.date)
            if let id = item.destinationCardID {
                dates[id] = max(dates[id] ?? .distantPast, item.date)
            }
        }
        checkActivityCache = (paymentsRevision, now, next, dates)
        return dates
    }

    func recoveryCandidate(checks: [String: Double], setup: Double, later: Double) -> Card? {
        guard !sharing.isActive, !isWriteBlocked, plan.contains(now),
              let gap = calendar.date(byAdding: .day, value: -3, to: startOfToday),
              let cooldown = calendar.date(byAdding: .day, value: -7, to: startOfToday) else { return nil }
        if later > cooldown.timeIntervalSince1970 && later <= now.timeIntervalSince1970 { return nil }
        let activity = checkActivity()
        let candidates = quickLogCards.filter { card in
            guard availableBalance(of: card) != nil else { return false }
            let checked = checks[checkKey(card.id)] ?? 0
            if checked > cooldown.timeIntervalSince1970 && checked <= now.timeIntervalSince1970 { return false }
            return !(card.balanceAdjustments ?? []).contains { $0.date > cooldown && $0.date <= now }
        }
        let reference = setup > 0 && setup <= now.timeIntervalSince1970 ? Date(timeIntervalSince1970: setup) : plan.start
        if let quiet = candidates.first(where: { card in
            let last = max(reference, activity[card.id] ?? reference)
            return calendar.startOfDay(for: last) <= gap
        }) { return quiet }
        return balanceCheckCandidate(after: nil, candidates: candidates, checks: checks)
    }

    func checkKey(_ id: Card.ID) -> String {
        (widgetLedgerID?.uuidString ?? "local") + "." + id.uuidString
    }

    /// The cards money can be logged to from Today: the ones you live on.
    var quickLogCards: [Card] {
        activeCards.filter(\.isSpendable)
    }

    /// The card Log again saves to. The stored choice while it is still a card you
    /// live on; otherwise the default card if you live on it; otherwise the first one.
    func quickLogTarget(storedID: String) -> Card? {
        let spendable = quickLogCards
        if let id = UUID(uuidString: storedID), let chosen = spendable.first(where: { $0.id == id }) { return chosen }
        if let fallback = defaultCard, fallback.isSpendable { return fallback }
        return spendable.first
    }

    /// The pills for a card in `currencyCode`: see `QuickLogRanking`.
    func quickLogItems(currencyCode: String, limit: Int = 3) -> [QuickLogItem] {
        let (payments, now, calendar) = (self.payments, self.now, self.calendar)
        if let cached = quickLogCache, cached.paymentsRevision == paymentsRevision,
           cached.clockRevision == clockRevision,
           let items = cached.values[currencyCode]?[limit] { return items }
        let items = QuickLogRanking.items(from: payments, currencyCode: currencyCode, now: now, calendar: calendar, limit: limit)
        readModelBuildCounts.quickLog &+= 1
        if quickLogCache?.paymentsRevision != paymentsRevision || quickLogCache?.clockRevision != clockRevision {
            quickLogCache = (paymentsRevision, clockRevision, [:])
        }
        quickLogCache?.values[currencyCode, default: [:]][limit] = items
        return items
    }

    /// The cards a pill can be logged to just this once (its long-press menu):
    /// every other card you live on in the pill's currency.
    func quickLogAlternatives(for item: QuickLogItem, excluding cardID: Card.ID) -> [Card] {
        quickLogCards.filter { $0.id != cardID && $0.currencyCode == item.template.amount.currencyCode }
    }

    /// Logs a copy of `template` to `cardID`, dated now. Offers Undo as "Logged …"
    /// for `FinancialInteractionTiming.quickLogUndoWindow`. If it can't be saved (not a card you live on
    /// in that currency, or saving is blocked) it says so above the tab bar, since a
    /// one-tap action has no sheet to show a problem in.
    @discardableResult
    func quickLog(_ template: Payment, to cardID: Card.ID, allowTracked: Bool = false) -> Bool {
        guard template.categoryAllocations == nil else { return false }
        refreshTransactionClock()
        guard let target = card(id: cardID), target.isActive, (allowTracked || target.isSpendable),
              target.currencyCode == template.amount.currencyCode else {
            post(.paymentNeedsMatchingCard)
            return false
        }
        let payment = Payment(
            kind: .moneyOut,
            amount: template.amount,
            category: template.category,
            cardID: target.id,
            note: template.note,
            date: now
        )
        guard save(payment, isQuickLog: true) else {
            post(.paymentNeedsMatchingCard)
            return false
        }
        return true
    }

    /// The Today stack's cards. "To spend" sums the cards you live on, so with only
    /// one it would repeat that card's balance right above it: it appears from the
    /// second card you live on. Tracked cards keep their own strips either way.
    var todayStackSummaries: [CardSummary] {
        todayStackSummaries(locale: AppLanguage.activeEffectiveLocale())
    }

    func todayStackSummaries(locale: Locale) -> [CardSummary] {
        // Read the inputs on cache hits too, so Observation keeps tracking them.
        _ = (cards, payments, plan, rates, now, calendar)
        let key = TodaySummaryCacheKey(cards: cardsRevision, payments: paymentsRevision,
                                       plan: planRevision, rates: ratesRevision,
                                       cutoff: effectiveDateCutoff, locale: locale)
        if let cached = todaySummariesCache, cached.key == key {
            return cached.value
        }
        let summaries = cardSummaries(locale: locale).filter { summary in
            guard case .card(let id) = summary.id else { return true }
            return card(id: id)?.isActive ?? true
        }
        let value = activeCards.count(where: \.isSpendable) < 2 ? summaries.filter { $0.id != .all } : summaries
        readModelBuildCounts.summaries &+= 1
        todaySummariesCache = (key, value, value.map(\.id))
        return value
    }

    var todayStackIDs: [CardFilter] {
        _ = todayStackSummaries
        return todaySummariesCache?.ids ?? []
    }

    /// The raised panel only displays three rows; single-pass O(N) top-3 selection
    /// matching `newestFirst()` order (including equal-date reverse store order).
    func recentPayments(for filter: CardFilter) -> [Payment] {
        let payments = self.payments
        let cutoff = effectiveDateCutoff
        if let cached = recentPaymentsCache, cached.paymentsRevision == paymentsRevision,
           cached.cutoff == cutoff,
           let value = cached.values[filter] { return value }
        var top: [(index: Int, payment: Payment)] = []
        top.reserveCapacity(4)
        for (index, payment) in payments.enumerated() where payment.date < cutoff && filter.includes(payment) {
            if top.count == 3 {
                let tail = top[2]
                if payment.date < tail.payment.date { continue }
            }
            var insertAt = top.count
            for i in 0..<top.count {
                let existing = top[i]
                if payment.date > existing.payment.date || (payment.date == existing.payment.date && index > existing.index) {
                    insertAt = i
                    break
                }
            }
            if insertAt < 3 {
                top.insert((index, payment), at: insertAt)
                if top.count > 3 { top.removeLast() }
            }
        }
        let value = top.map(\.payment)
        readModelBuildCounts.recent &+= 1
        if recentPaymentsCache?.paymentsRevision != paymentsRevision || recentPaymentsCache?.cutoff != cutoff {
            recentPaymentsCache = (paymentsRevision, cutoff, [:])
        }
        recentPaymentsCache?.values[filter] = value
        return value
    }

    /// All unpaid obligations due before the end of this cycle, including
    /// overdue bills. The Today presentation chooses its own display order.
    var billsDueBeforePayday: [Bill] {
        bills.filter { !$0.isPaid && $0.dueDate < plan.end }.sorted {
            if $0.dueDate != $1.dueDate { return $0.dueDate < $1.dueDate }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

extension MoneyStore {
    func checkDates(_ data: Data) -> [String: Double] {
        (try? JSONDecoder().decode([String: Double].self, from: data)) ?? [:]
    }

    func recordCheck(_ id: Card.ID, in data: Data) -> Data {
        let valid = Set(cards.map { checkKey($0.id) })
        var dates = checkDates(data).filter { valid.contains($0.key) }
        dates[checkKey(id)] = now.timeIntervalSince1970
        return (try? JSONEncoder().encode(dates)) ?? data
    }
}
