import Foundation

/// Moves the plan on when payday passes.
///
/// A pay period is a cycle, not a one-off. When `plan.end` arrives the cycle closes,
/// a summary of it is kept, every repeating bill moves to its next due date with its
/// paid mark cleared, and the next cycle opens with the spendable cash that is
/// actually there — so the daily number keeps being true without anyone maintaining it.
///
/// It loops, so a phone left closed across three paydays catches up in one go.
enum CycleRoller {
    struct Result: Equatable {
        var plan: SpendingPlan
        var bills: [Bill]
        /// Oldest first. One per cycle that closed.
        var archived: [CycleSummary]
    }

    /// A cycle can only be this many days long. Guards against a plan whose dates
    /// were saved wrong making the loop run for ever.
    static let maxCyclesPerRoll = 400

    /// Rolls `plan` forward until it contains `now`. `nil` when payday has not passed.
    static func roll(
        plan: SpendingPlan,
        bills: [Bill],
        payments: [Payment],
        cards: [Card],
        now: Date,
        calendar: Calendar,
        convert: (Money) -> Money? = { _ in nil }
    ) -> Result? {
        let today = calendar.startOfDay(for: now)
        guard plan.activation != .trackingOnly, today >= calendar.startOfDay(for: plan.end),
              cards.allSatisfy({ !$0.isActive || $0.hasKnownBalance(at: plan.start) }) else { return nil }

        var plan = plan
        var bills = bills
        var archived: [CycleSummary] = []
        let incomeCutoff = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        var rolls = 0

        while today >= calendar.startOfDay(for: plan.end), rolls < maxCyclesPerRoll {
            rolls += 1
            let closing = plan
            let nextStart = calendar.startOfDay(for: closing.end)
            let rhythm = closing.rhythm ?? PayRhythm.inferred(fromDays: closing.days(calendar: calendar))
            let anchor = rhythm == .monthly ? closing.resolvedMonthlyAnchor(calendar: calendar) : nil
            let nextEnd = rhythm.nextPayday(
                after: nextStart,
                lastCycleDays: closing.days(calendar: calendar),
                calendar: calendar,
                monthlyAnchorDay: anchor
            )

            guard nextEnd > nextStart else { break }
            bills = materialize(bills, before: closing.end, calendar: calendar)
            var summaryPlan = closing
            if nextStart > closing.start, nextStart < closing.end {
                summaryPlan.end = nextStart
            }
            if let finalLimit = limit(for: summaryPlan, payments: payments, cards: cards, incomeBefore: nextStart) {
                summaryPlan.limit = finalLimit
            }
            archived.append(summary(of: summaryPlan, payments: payments, bills: bills))

            let opening = spendableCash(
                at: nextStart,
                cards: cards,
                payments: payments,
                currencyCode: closing.currencyCode,
                convert: convert
            )

            plan.start = nextStart
            plan.end = nextEnd
            plan.rhythm = rhythm
            plan.monthlyAnchorDay = anchor
            plan.cycleOpeningCash = opening
            plan.limit = Money(minorUnits: opening, currencyCode: closing.currencyCode)
            // Money put aside belongs to the cycle that held it.
            plan.setAside = nil
            plan.pendingPaydayIncome = singlePay(in: summaryPlan.start..<max(summaryPlan.start, summaryPlan.end),
                currency: closing.currencyCode, cards: cards, payments: payments)?.amount
        }

        // Intermediate cycles get their final limit at the top of the next pass.
        // Only the current cycle needs today's cutoff.
        if !archived.isEmpty, let derived = limit(for: plan, payments: payments, cards: cards, incomeBefore: incomeCutoff) {
            plan.limit = derived
        }
        return archived.isEmpty ? nil : Result(plan: plan, bills: materialize(bills, before: plan.end, calendar: calendar), archived: archived)
    }

    /// Only offer to repeat an unambiguous pay deposit. Never turn several
    /// deposits or a converted amount into one new salary transaction.
    static func singlePay(in period: Range<Date>, currency: String, cards: [Card], payments: [Payment]) -> Payment? {
        let eligible = Set(cards.filter { $0.isActive && $0.isSpendable }.map(\.id))
        var pay: Payment?
        for item in payments where item.kind == .moneyIn && item.category == .income &&
            period.contains(item.date) && eligible.contains(item.cardID) {
            guard pay == nil, item.amount.currencyCode == currency, item.amount.minorUnits > 0,
                  item.addedBy == nil else { return nil }
            pay = item
        }
        return pay
    }

    /// How the cycle that is closing went.
    static func summary(of plan: SpendingPlan, payments: [Payment], bills: [Bill]) -> CycleSummary {
        var spent = 0
        var unpriced = false
        for payment in payments where plan.contains(payment.date) && payment.kind != .move {
            if payment.isConversionPending(planCurrency: plan.currencyCode) || payment.planAmount.currencyCode != plan.currencyCode {
                unpriced = true
            } else if payment.isSpending {
                spent = spent.addingClamped(payment.planAmount.minorUnits)
            }
        }
        let due = bills.filter { plan.contains($0.dueDate) }
        var summary = CycleSummary(
            start: plan.start,
            end: plan.end,
            limit: plan.limit,
            spent: Money(minorUnits: spent, currencyCode: plan.currencyCode),
            billsPaid: due.count { $0.paidOn.map { $0 < plan.end } == true },
            billsDue: due.count
        )
        summary.hasUnpricedPayments = unpriced
        return summary
    }

    /// Materialize independent obligations, retaining paid and overdue history.
    /// Generate from the original anchor rather than repeatedly adding a month
    /// to a shortened February date. Keep one upcoming occurrence beyond the horizon.
    static func materialize(_ bills: [Bill], before end: Date, calendar: Calendar, skippingPaidDays: [UUID: Set<Date>] = [:]) -> [Bill] {
        var result = bills
        for group in Dictionary(grouping: bills, by: \.recurringID).values {
            guard !group.contains(where: { $0.seriesClosed == true || $0.isInstallment }), var latest = group.max(by: { $0.dueDate < $1.dueDate }) else { continue }
            let anchor = latest.scheduleAnchor ?? latest.dueDate
            var index = latest.occurrenceIndex ?? 0
            let series = latest.recurringID
            for _ in 0..<maxCyclesPerRoll {
                let skipped = skippingPaidDays[series]?.contains(calendar.startOfDay(for: latest.dueDate)) == true
                guard (latest.dueDate < end || skipped), index < Int.max / 14 - 1 else { break }
                index += 1
                let components: DateComponents = switch latest.repeats {
                case .weekly: DateComponents(day: index * 7)
                case .everyTwoWeeks: DateComponents(day: index * 14)
                case .monthly: DateComponents(month: index)
                case .everyThreeMonths: DateComponents(month: index * 3)
                case .yearly: DateComponents(year: index)
                }
                guard let due = calendar.date(byAdding: components, to: anchor), due > latest.dueDate else { break }
                var next = Bill(name: latest.name, amount: latest.amount, dueDate: due, repeats: latest.repeats, systemImage: latest.systemImage, category: latest.category, isSubscription: latest.isSubscription)
                next.subscriptionLineageID = latest.subscriptionLineageID
                next.planValuation = latest.planValuation
                next.seriesID = series
                next.scheduleAnchor = anchor
                next.occurrenceIndex = index
                result.append(next)
                latest = next
            }
        }
        return result
    }

    static func nextDueDate(after date: Date, repeats: Bill.Repeat, calendar: Calendar) -> Date {
        let components: DateComponents = switch repeats {
        case .weekly: DateComponents(day: 7)
        case .everyTwoWeeks: DateComponents(day: 14)
        case .monthly: DateComponents(month: 1)
        case .everyThreeMonths: DateComponents(month: 3)
        case .yearly: DateComponents(year: 1)
        }
        return calendar.date(byAdding: components, to: date) ?? date
    }

    /// Money that can actually be spent, in the plan's currency, as it stood at `date`.
    ///
    /// Only cards marked spendable count: a credit card or a savings pot is tracked
    /// but is not money to live on. A card in another currency needs a rate; without
    /// one it is left out rather than guessed at.
    static func spendableCash(
        at date: Date,
        cards: [Card],
        payments: [Payment],
        currencyCode: String,
        convert: (Money) -> Money?
    ) -> Int {
        var movements: [Card.ID: Int] = [:]
        for payment in payments where payment.date < date {
            payment.accumulateMovements(into: &movements)
        }
        var total = 0
        for card in cards where card.isActive && card.isSpendable {
            let balance = Money(
                minorUnits: card.openingBalance.addingClamped(movements[card.id] ?? 0).addingClamped((card.balanceAdjustments ?? []).filter { $0.date < date }.map { $0.delta.minorUnits }.clampedSum),
                currencyCode: card.currencyCode
            )
            let inPlanCurrency = card.currencyCode == currencyCode ? balance : convert(balance)
            guard let inPlanCurrency else { continue }
            total = total.addingClamped(inPlanCurrency.minorUnits)
        }
        // Overdrawn is not a negative plan: it is no money to share out.
        return max(0, total)
    }

    /// L for a cycle in progress: the cash it opened with, plus money that has
    /// arrived since. Income mid-cycle raises the daily number instead of being
    /// counted only on the card.
    static func limit(for plan: SpendingPlan, payments: [Payment], cards: [Card], incomeBefore cutoff: Date = .distantFuture) -> Money? {
        guard plan.activation != .trackingOnly, let opening = plan.cycleOpeningCash,
              cards.allSatisfy({ !$0.isActive || $0.hasKnownBalance(at: plan.start) }) else { return nil }
        let spendableIDs = Set(cards.filter { $0.isActive && $0.isSpendable }.map(\.id))
        let trackedIDs = Set(cards.filter { $0.isActive && !$0.isSpendable }.map(\.id))
        let arrived = payments
            .filter { plan.contains($0.date) && $0.date < cutoff && $0.kind == .moneyIn && spendableIDs.contains($0.cardID) }
            .map(\.planAmount.minorUnits)
            .clampedSum
        // Refunds on tracked (non-spendable) credit cards offset current-cycle
        // spending on that card so a refunded purchase doesn't permanently
        // consume the cycle budget, capped at the card's current-cycle spend.
        var trackedSpend: [Card.ID: Int] = [:]
        var trackedRefunds: [Card.ID: Int] = [:]
        for payment in payments where plan.contains(payment.date) && payment.date < cutoff && trackedIDs.contains(payment.cardID) {
            guard payment.planAmount.currencyCode == plan.currencyCode,
                  !payment.isConversionPending(planCurrency: plan.currencyCode) else { continue }
            if payment.isSpending {
                trackedSpend[payment.cardID, default: 0] = trackedSpend[payment.cardID, default: 0].addingClamped(payment.planAmount.minorUnits)
            } else if payment.kind == .moneyIn && payment.category == .refund {
                trackedRefunds[payment.cardID, default: 0] = trackedRefunds[payment.cardID, default: 0].addingClamped(payment.planAmount.minorUnits)
            }
        }
        let trackedRefundCredit = trackedRefunds.reduce(0) { total, pair in
            total.addingClamped(min(pair.value, trackedSpend[pair.key] ?? 0))
        }
        // Transfers within the same spendability class do not change the budget.
        // Across the boundary they change the available pool, not income or expenses.
        let transfers = payments.filter { plan.contains($0.date) && $0.date < cutoff && $0.kind == .move }
        let offsets = settledCharges(plan: plan, cards: cards, payments: payments, transfers: transfers, spendable: spendableIDs, cutoff: cutoff)
        let adjustment = transfers.reduce(0) { total, payment in
            guard let destination = payment.destinationCardID, payment.destinationAmount != nil,
                  payment.planAmount.currencyCode == plan.currencyCode else { return total }
            let sourceSpendable = spendableIDs.contains(payment.cardID)
            let destinationSpendable = spendableIDs.contains(destination)
            if sourceSpendable == destinationSpendable { return total }
            let receivedValue = payment.destinationPlanAmount ?? payment.planAmount
            guard receivedValue.currencyCode == plan.currencyCode else { return total }
            let cost = payment.planAmount.minorUnits.subtractingClamped(offsets[payment.id] ?? 0)
            return sourceSpendable ? total.subtractingClamped(cost) : total.addingClamped(receivedValue.minorUnits)
        }
        let corrections = cards.filter { $0.isActive && $0.isSpendable }.flatMap { $0.balanceAdjustments ?? [] }.filter { plan.contains($0.date) && $0.date < cutoff }.compactMap { $0.planDelta }.filter { $0.currencyCode == plan.currencyCode }.map(\.minorUnits).clampedSum
        return Money(minorUnits: max(0, opening.addingClamped(arrived).addingClamped(trackedRefundCredit).addingClamped(adjustment).addingClamped(corrections)), currencyCode: plan.currencyCode)
    }
}

extension CycleRoller {
    /// Rebuild from the ledger so edits, undo and a new cycle need no stored payoff flags.
    /// Tracked accounts can be either cash or liabilities. Only debt created by
    /// expenses already counted in this cycle can offset a spendable transfer.
    private static func settledCharges(
        plan: SpendingPlan, cards: [Card], payments: [Payment], transfers: [Payment],
        spendable: Set<Card.ID>, cutoff: Date
    ) -> [Payment.ID: Int] {
        let targets = Set(transfers.compactMap { spendable.contains($0.cardID) ? $0.destinationCardID : nil })
        let tracked = cards.filter { $0.isActive && !$0.isSpendable && targets.contains($0.id) }
        guard !tracked.isEmpty else { return [:] }
        struct Entry {
            let date: Date
            let change: Int
            let payment: Payment?
            let tieID: String

            var sortRank: Int {
                guard let payment else { return 1 }
                switch payment.kind {
                case .moneyOut: return 0
                case .moneyIn: return 1
                case .move: return 2
                }
            }
        }
        var balances: [Card.ID: Int] = [:]
        var entries: [Card.ID: [Entry]] = [:]
        for card in tracked {
            balances[card.id] = card.openingBalance
            for item in card.balanceAdjustments ?? [] where item.date < cutoff && item.date < plan.end {
                if item.date < plan.start {
                    balances[card.id] = balances[card.id, default: 0].addingClamped(item.delta.minorUnits)
                } else {
                    entries[card.id, default: []].append(Entry(
                        date: item.date, change: item.delta.minorUnits, payment: nil,
                        tieID: "\(item.delta.minorUnits):\(item.note ?? "")"
                    ))
                }
            }
        }
        func record(_ payment: Payment, on id: Card.ID) {
            guard let balance = balances[id] else { return }
            let change = payment.movement(on: id)
            if payment.date < plan.start {
                balances[id] = balance.addingClamped(change)
            } else {
                entries[id, default: []].append(Entry(date: payment.date, change: change, payment: payment, tieID: payment.id.uuidString))
            }
        }
        for payment in payments where payment.date < cutoff && payment.date < plan.end {
            record(payment, on: payment.cardID)
            if let id = payment.destinationCardID, id != payment.cardID { record(payment, on: id) }
        }
        var offsets: [Payment.ID: Int] = [:]
        for card in tracked {
            var balance = balances[card.id] ?? 0
            var counted = 0
            // Deterministic tie-breaking: spending before credits/adjustments before repayment moves, then UUID.
            for entry in (entries[card.id] ?? []).sorted(by: {
                if $0.date != $1.date { return $0.date < $1.date }
                if $0.sortRank != $1.sortRank { return $0.sortRank < $1.sortRank }
                return $0.tieID < $1.tieID
            }) {
                let before = max(0, 0.subtractingClamped(balance))
                balance = balance.addingClamped(entry.change)
                let debt = max(0, 0.subtractingClamped(balance))
                if let charge = entry.payment, charge.isSpending {
                    counted = counted.addingClamped(debt.subtractingClamped(before))
                    continue
                }
                // Refunds extinguish current purchases first. Other credits
                // retire older debt first, including principal from prior cycles.
                if entry.payment?.category == .refund, entry.payment?.kind == .moneyIn {
                    counted = max(0, counted.subtractingClamped(entry.change))
                }
                let covered = max(0, counted.subtractingClamped(debt))
                counted = min(counted, debt)
                guard covered > 0, entry.change > 0, let move = entry.payment,
                      move.kind == .move, spendable.contains(move.cardID),
                      move.planAmount.currencyCode == plan.currencyCode, move.planAmount.minorUnits > 0 else { continue }
                // Apportion the actual frozen transfer cost, never a live FX quote.
                let cost = move.planAmount.minorUnits
                let product = cost.multipliedFullWidth(by: min(covered, entry.change))
                let division = entry.change.dividingFullWidth(product)
                offsets[move.id] = division.quotient + (division.remainder >= entry.change - division.remainder ? 1 : 0)
            }
        }
        return offsets
    }
}
