import Foundation
import os

struct CardCycleFlow: Equatable, Sendable {
    var income: Int = 0
    var expenses: Int = 0
    // Own-account movements are intentionally separate from income and spending.
    var transfersIn: Int = 0
    var transfersOut: Int = 0

    var netExternal: Int { income.subtractingClamped(expenses) }
}

extension MoneyStore {
    /// External flows and separately recorded transfer legs in each card's own currency.
    /// Computed once per relevant domain revision; never changes the financial ledger.
    var cardCycleFlows: [UUID: CardCycleFlow] {
        let (cards, payments, plan) = (self.cards, self.payments, self.plan)
        let cutoff = effectiveDateCutoff
        if let cached = cardCycleFlowsCache,
           cached.cardsRevision == cardsRevision,
           cached.paymentsRevision == paymentsRevision,
           cached.planRevision == planRevision,
           cached.cutoff == cutoff {
            return cached.value
        }
        let currencies = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.currencyCode) })
        var flows = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, CardCycleFlow()) })
        for payment in payments where payment.date < cutoff && plan.contains(payment.date) {
            guard currencies[payment.cardID] == payment.amount.currencyCode else { continue }
            switch payment.kind {
            case .moneyIn:
                flows[payment.cardID, default: CardCycleFlow()].income = (flows[payment.cardID]?.income ?? 0).addingClamped(payment.amount.minorUnits)
            case .moneyOut:
                flows[payment.cardID, default: CardCycleFlow()].expenses = (flows[payment.cardID]?.expenses ?? 0).addingClamped(payment.amount.minorUnits)
            case .move:
                flows[payment.cardID, default: CardCycleFlow()].transfersOut =
                    (flows[payment.cardID]?.transfersOut ?? 0).addingClamped(payment.amount.minorUnits)
                // Legacy one-sided transfers never invent a destination amount.
                if let id = payment.destinationCardID, let received = payment.destinationAmount,
                   currencies[id] == received.currencyCode {
                    flows[id, default: CardCycleFlow()].transfersIn =
                        (flows[id]?.transfersIn ?? 0).addingClamped(received.minorUnits)
                }
            }
        }
        cardCycleFlowsCache = (cardsRevision, paymentsRevision, planRevision, cutoff, flows)
        return flows
    }

    // MARK: Pay cycles

    /// Moves the plan on when payday has passed, closing every cycle that ended
    /// while the app was shut. Called at launch and whenever the app comes forward.
    ///
    /// Without this the plan's dates stay where onboarding left them: `daysLeft`
    /// clamps to 1, every new payment falls outside the plan and stops counting,
    /// and the daily number freezes at the whole limit for ever.
    @discardableResult
    func rollCyclesIfNeeded(persistImmediately: Bool = true) -> Bool {
        guard !isWriteBlocked, !(sharing.isActive && !sharing.isOwner) else { return false }
        let currencyCode = self.currencyCode
        let rates = self.rates
        guard let result = CycleRoller.roll(
            plan: plan,
            bills: bills,
            payments: payments,
            cards: cards,
            now: now,
            calendar: calendar,
            convert: { rates?.convert($0, to: currencyCode) }
        ) else { return false }

        plan = result.plan
        bills = result.bills
        archivedCycles.append(contentsOf: result.archived)
        // Two years of history is plenty to look back over.
        if archivedCycles.count > 24 {
            archivedCycles.removeFirst(archivedCycles.count - 24)
        }
        // Several cycles can close at once; the newest is the one worth showing,
        // and only if anything happened in it. A cycle that rolled with nothing
        // spent and no bill due has nothing to report, and "£700 left over, 0 of
        // 0 bills paid" is a card asking to be dismissed.
        unseenCycleSummary = result.archived.last.flatMap { summary in
            summary.spent.minorUnits != 0 || summary.billsDue > 0 || summary.hasUnpricedPayments == true ? summary : nil
        }
        if persistImmediately { persist() }
        return true
    }

    func dismissCycleSummary() {
        guard !isWriteBlocked, unseenCycleSummary != nil else { return }
        unseenCycleSummary = nil
        persist()
    }

    /// The start of tomorrow. Balances and income count transactions through the end
    /// of the local day; anything dated later waits for its own day.
    var effectiveDateCutoff: Date {
        // Read the clock even on a cache hit so Observation tracks midnight.
        let (now, calendar) = (self.now, self.calendar)
        if let cached = dateCutoffCache, cached.clockRevision == clockRevision { return cached.value }
        let value = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        dateCutoffCache = (clockRevision, value)
        return value
    }

    func syncDerivedLimit() {
        guard let derived = CycleRoller.limit(for: plan, payments: payments, cards: cards, incomeBefore: effectiveDateCutoff) else { return }
        if derived != plan.limit {
            plan.limit = derived
        }
        if let setAside = plan.setAside, setAside > plan.limit.minorUnits {
            let clamped = max(0, plan.limit.minorUnits)
            plan.setAside = clamped == 0 ? nil : clamped
        }
    }

    /// Changes the pay cycle from Settings: a new payday, a different rhythm, or
    /// cards moving in and out of the daily number.
    func updatePlan(payday: Date, rhythm: PayRhythm) {
        guard !isWriteBlocked, plan.activation != .trackingOnly else { return }
        // First, so what the save republishes already sees a chosen payday.
        UserDefaults.standard.removeObject(forKey: Self.paydayPendingKey)
        applyPlanDates(payday: payday, rhythm: rhythm)
        persist()
    }

    /// True from the moment setup opens until a payday is chosen. Today shows
    /// "Get started" while it is, so skipping setup is never a dead end.
    static let paydayPendingKey = "setup.paydayPending"

    private func applyPlanDates(payday: Date, rhythm: PayRhythm) {
        let end = max(calendar.startOfDay(for: payday), calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday)
        let keepAnchor = rhythm == .monthly && plan.rhythm == .monthly
            && calendar.isDate(end, inSameDayAs: plan.end)
        let anchor = keepAnchor ? plan.resolvedMonthlyAnchor(calendar: calendar) : calendar.component(.day, from: end)
        plan.end = end
        plan.rhythm = rhythm
        plan.monthlyAnchorDay = rhythm == .monthly ? anchor : nil
        refreshOpeningCash()
        clampSetAsideToAvailable()
    }

    enum PlanDraftResult: Equatable {
        case saved, invalidAmount, unavailableAccount, exceedsReserve, writeFailed
    }

    struct PlanDraftBasisKey: Equatable {
        let paydayStart: Date
        let spendable: [Card.ID: Bool]
        let cardsRevision: Int
        let paymentsRevision: Int
        let billsRevision: Int
        let planRevision: Int
        let ratesRevision: Int
        let goalsRevision: Int
        let clockRevision: Int
    }

    struct PlanDraftBasis: Equatable, Sendable {
        enum ReserveValidation: Equatable, Sendable {
            case invalid
            case exceedsCap(Money)
            case valid(Money)

            var money: Money? {
                switch self {
                case .invalid: nil
                case .exceedsCap(let m), .valid(let m): m
                }
            }
        }

        let reserveCap: Int
        let previewCash: Money
        let previewCycleLimit: Money
        let hasAnySpendableCard: Bool
        let currencyCode: String

        /// O(1) numeric validation against the cached draft cap (zero payment/bill rescans).
        func validateReserve(_ major: Decimal?) -> ReserveValidation {
            guard let major, major >= 0,
                  let amount = Money.checked(major: major, currencyCode: currencyCode) else {
                return .invalid
            }
            return amount.minorUnits > reserveCap ? .exceedsCap(amount) : .valid(amount)
        }
    }

    /// Cached immutable draft basis for `EditPlanSheet`. Rebuilt only when payday,
    /// staged spendable overrides, or relevant financial revisions change — never when
    /// typing into the reserve/put-aside text field.
    func planDraftBasis(payday: Date, spendable: [Card.ID: Bool]) -> PlanDraftBasis {
        let (cards, payments, bills, plan, rates, goals, now, calendar) =
            (self.cards, self.payments, self.bills, self.plan, self.rates, self.savingsGoals, self.now, self.calendar)
        _ = (goals, now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday
        let paydayStart = max(calendar.startOfDay(for: payday), tomorrow)
        let key = PlanDraftBasisKey(
            paydayStart: paydayStart,
            spendable: spendable,
            cardsRevision: cardsRevision,
            paymentsRevision: paymentsRevision,
            billsRevision: billsRevision,
            planRevision: planRevision,
            ratesRevision: ratesRevision,
            goalsRevision: goalsRevision,
            clockRevision: clockRevision
        )
        if let cached = planDraftBasisCache, cached.key == key {
            return cached.value
        }

        let currencyCode = self.currencyCode
        let convert: (Money) -> Money? = { rates?.convert($0, to: currencyCode) }

        // Cards as displayed in EditPlanSheet toggles (used for previewCash & previewCycleLimit).
        let displayStagedCards = cards.map { card in
            var copy = card
            copy.isSpendable = spendable[card.id] ?? card.isSpendable
            return copy
        }
        // Cards filtered by commit eligibility (used for reserveCap).
        let commitStagedCards = cards.map { card in
            var copy = card
            if card.isActive, let value = spendable[card.id], !value || !hasLinkedSavingsGoal(cardID: card.id) {
                copy.isSpendable = value
            }
            return copy
        }

        let previewCashUnits = CycleRoller.spendableCash(
            at: tomorrow,
            cards: displayStagedCards,
            payments: payments,
            currencyCode: currencyCode,
            convert: convert
        )
        let previewCash = Money(minorUnits: previewCashUnits, currencyCode: currencyCode)

        let previewCycleLimit: Money
        if plan.cycleOpeningCash != nil {
            var previewPlan = plan
            previewPlan.end = paydayStart
            previewPlan.cycleOpeningCash = CycleRoller.spendableCash(
                at: previewPlan.start,
                cards: displayStagedCards,
                payments: payments,
                currencyCode: currencyCode,
                convert: convert
            )
            previewCycleLimit = CycleRoller.limit(for: previewPlan, payments: payments, cards: displayStagedCards, incomeBefore: tomorrow) ?? plan.limit
        } else {
            previewCycleLimit = plan.limit
        }

        var draft = plan
        draft.end = paydayStart
        draft.setAside = nil
        if draft.cycleOpeningCash != nil {
            draft.cycleOpeningCash = CycleRoller.spendableCash(
                at: draft.start,
                cards: commitStagedCards,
                payments: payments,
                currencyCode: currencyCode,
                convert: convert
            )
            if let limit = CycleRoller.limit(for: draft, payments: payments, cards: commitStagedCards, incomeBefore: tomorrow) {
                draft.limit = limit
            }
        }
        let expanded = CycleRoller.materialize(bills, before: draft.end, calendar: calendar)
        let cap = reserveCap(plan: draft, payments: payments, bills: expanded, rates: rates)

        let basis = PlanDraftBasis(
            reserveCap: cap,
            previewCash: previewCash,
            previewCycleLimit: previewCycleLimit,
            hasAnySpendableCard: displayStagedCards.contains(where: \.isSpendable),
            currencyCode: currencyCode
        )
        planDraftBasisBuildCount &+= 1
        planDraftBasisCache = (key, basis)
        return basis
    }

    /// What Today would show for a payday that is not saved yet: the same rules, run on a copy of the plan.
    /// Setup uses it so the number it promises is the number Today shows after Start.
    func setupPreview(payday: Date) -> DailyAllowance? {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday
        let paydayStart = max(calendar.startOfDay(for: payday), tomorrow)
        let code = currencyCode
        let rates = self.rates
        let convert: (Money) -> Money? = { rates?.convert($0, to: code) }
        var draft = plan
        draft.end = paydayStart
        draft.setAside = nil
        draft.cycleOpeningCash = CycleRoller.spendableCash(
            at: draft.start, cards: cards, payments: payments, currencyCode: code, convert: convert
        )
        if let limit = CycleRoller.limit(for: draft, payments: payments, cards: cards, incomeBefore: tomorrow) {
            draft.limit = limit
        }
        let expanded = CycleRoller.materialize(bills, before: draft.end, calendar: calendar)
        return AllowanceCalculator.compute(
            plan: draft, payments: payments.countedTowardDailyNumber(cards: cards),
            bills: expanded, now: now, calendar: calendar, rates: rates
        )
    }

    /// Pure draft calculation, using the same obligation and spending rules as commit.
    func planDraftReserveCap(payday: Date, spendable: [Card.ID: Bool]) -> Int {
        planDraftBasis(payday: payday, spendable: spendable).reserveCap
    }

    /// Save the complete draft once, or restore all touched financial state.
    @discardableResult
    func commitPlanDraft(payday: Date, rhythm: PayRhythm, spendable: [Card.ID: Bool], setAside: Int) -> Bool {
        commitPlanDraftDetailed(payday: payday, rhythm: rhythm, spendable: spendable, setAside: setAside) == .saved
    }

    func commitPlanDraftDetailed(payday: Date, rhythm: PayRhythm, spendable: [Card.ID: Bool], setAside: Int) -> PlanDraftResult {
        guard !isWriteBlocked else { return .writeFailed }
        guard plan.activation != .trackingOnly else { return .unavailableAccount }
        guard setAside >= 0 else { return .invalidAmount }
        guard !spendable.contains(where: { id, value in
            card(id: id)?.isActive != true || (value && (hasLinkedSavingsGoal(cardID: id) || card(id: id)?.hasKnownBalance(at: plan.start) != true))
        }) else { return .unavailableAccount }
        let priorCards = cards
        let priorPlan = plan
        let priorBills = bills
        for index in cards.indices where cards[index].isActive {
            if let value = spendable[cards[index].id] { cards[index].isSpendable = value }
        }
        plan.setAside = nil
        applyPlanDates(payday: payday, rhythm: rhythm)
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        guard setAside <= maxSetAside else {
            cards = priorCards; plan = priorPlan; bills = priorBills
            return .exceedsReserve
        }
        plan.setAside = setAside == 0 ? nil : setAside
        if writer == nil { persist(); return .saved }
        do { try commitDurably(); return .saved }
        catch { cards = priorCards; plan = priorPlan; bills = priorBills; return .writeFailed }
    }

    /// Re-clamps `plan.setAside` after materializing bills and refreshing `plan.limit`
    /// so structural plan/card changes cannot leave `plan.spendable` negative.
    func clampSetAsideToAvailable() {
        guard plan.activation != .trackingOnly, let current = plan.setAside else { return }
        let expanded = CycleRoller.materialize(bills, before: plan.end, calendar: calendar)
        if expanded != bills { bills = expanded }
        syncDerivedLimit()
        let clamped = min(current, maxSetAside)
        plan.setAside = clamped == 0 ? nil : clamped
    }

    /// Re-reads the cash this cycle opened with. Needed when the cards it is
    /// derived from change: a card added, removed, or moved in or out of spending.
    ///
    /// A plan whose limit was typed in rather than derived keeps it. Switching one
    /// over mid-cycle would change the number under someone without being asked;
    /// its first rollover takes it over instead.
    func refreshOpeningCash() {
        guard plan.activation != .trackingOnly, plan.cycleOpeningCash != nil,
              cards.allSatisfy({ !$0.isActive || $0.hasKnownBalance(at: plan.start) }) else { return }
        let currencyCode = self.currencyCode
        let rates = self.rates
        plan.cycleOpeningCash = CycleRoller.spendableCash(
            at: plan.start,
            cards: cards,
            payments: payments,
            currencyCode: currencyCode,
            convert: { rates?.convert($0, to: currencyCode) }
        )
    }

    // MARK: Tracking-first read policy

    /// Activation is independent of account identity, amount and date.
    /// Legacy account-backed plans retain their original behavior.
    var budgetActivation: BudgetActivationState {
        plan.activation ?? (cards.isEmpty ? .trackingOnly : .active)
    }

    /// Structural gate only. Existing date/valuation checks still apply.
    var hasActivatedBudget: Bool {
        // No number from a payday nobody has chosen.
        !UserDefaults.standard.bool(forKey: Self.paydayPendingKey) &&
            budgetActivation == .active && !cards.isEmpty &&
            cards.allSatisfy { !$0.isActive || $0.hasKnownBalance(at: plan.start) }
    }

    /// New consumers must not treat a numeric fallback as an active budget.
    var availableAllowance: DailyAllowance? {
        guard !isWriteBlocked, hasActivatedBudget, plan.contains(now) else { return nil }
        return allowance
    }

    var availableForecast: PaydayForecast? {
        guard !isWriteBlocked, hasActivatedBudget, plan.contains(now) else { return nil }
        return forecast
    }

    /// Real recorded outflows for today's civil day, independent of a budget.
    /// Includes bills; excludes income and internal transfers. Missing frozen
    /// foreign valuations or overflowing totals make the result unavailable.
    var recordedSpendingToday: Money? {
        guard !isWriteBlocked else { return nil }
        // Register the real observation dependencies before reading an ignored
        // cache. Key by financial mutations and civil-day clock revisions,
        // not unrelated UI, geometry or animation changes.
        let (rows, currency, start, cutoff) = (payments, currencyCode, startOfToday, effectiveDateCutoff)
        if let cached = recordedSpendingCache, cached.paymentsRevision == paymentsRevision,
           cached.clockRevision == clockRevision, cached.currency == currency {
            return cached.value
        }
        let value = Self.recordedSpending(rows, currency: currency, start: start, cutoff: cutoff)
        recordedSpendingCache = (paymentsRevision, clockRevision, currency, value)
        return value
    }

    private static func recordedSpending(_ payments: [Payment], currency: String, start: Date, cutoff: Date) -> Money? {
        guard cutoff > start else { return nil }
        var total = 0
        for payment in payments where payment.isSpending && payment.date >= start && payment.date < cutoff {
            guard payment.amount.minorUnits > 0,
                  let units = EverydayInsights.frozenValue(payment, currency: currency), units >= 0
            else { return nil }
            let next = total.addingReportingOverflow(units)
            guard !next.overflow, next.partialValue < Int.max else { return nil }
            total = next.partialValue
        }
        return Money(minorUnits: total, currencyCode: currency)
    }

    /// Use the live account record so a stale editor cannot resurrect a balance.
    func availableBalance(of card: Card) -> Money? {
        guard !isWriteBlocked, let current = self.card(id: card.id),
              current.hasKnownBalance(at: effectiveDateCutoff) else { return nil }
        let value = balanceValuation(of: current)
        guard !value.hasOverflowed, value.balance.minorUnits != Int.min,
              value.balance.minorUnits != Int.max else { return nil }
        return value.balance
    }

    /// Strict optional cash result. Never present a partial account pool
    /// or a missing exchange rate as a confirmed spending figure.
    var availableSpendableCash: Money? {
        guard !isWriteBlocked, hasActivatedBudget else { return nil }
        let currency = currencyCode
        var total = 0
        for card in activeCards where card.isSpendable {
            guard let balance = availableBalance(of: card) else { return nil }
            let value = balance.currencyCode == currency ? balance : rates?.convert(balance, to: currency)
            guard let value, value.currencyCode == currency else { return nil }
            let next = total.addingReportingOverflow(value.minorUnits)
            guard !next.overflow, next.partialValue != Int.min, next.partialValue != Int.max else { return nil }
            total = next.partialValue
        }
        return Money(minorUnits: max(0, total), currencyCode: currency)
    }

    // MARK: Derived numbers

    var currencyCode: String { plan.currencyCode }

    /// The card bills and caught payments come out of: the chosen one, else the
    /// first card that is actually lived on, else the first card there is.
    var defaultCard: Card? {
        if let defaultCardID, let chosen = card(id: defaultCardID), chosen.isActive { return chosen }
        return activeCards.first(where: \.isSpendable) ?? activeCards.first ?? cards.first
    }

    /// Money that can be spent right now, across the cards that are lived on,
    /// in the plan's currency.
    var spendableCash: Money {
        let currencyCode = self.currencyCode
        let rates = self.rates
        let value = CycleRoller.spendableCash(
            at: effectiveDateCutoff,
            cards: activeCards,
            payments: payments,
            currencyCode: currencyCode,
            convert: { rates?.convert($0, to: currencyCode) }
        )
        return Money(minorUnits: value, currencyCode: currencyCode)
    }

    var allowance: DailyAllowance {
        // Read every input first, even on a cache hit, so Observation still
        // tracks them and views update when they change.
        let rates = self.rates
        let (plan, payments, bills, now, calendar) = (self.plan, self.payments, self.bills, self.now, self.calendar)
        let key = financialReadCacheKey
        if let cached = allowanceCache, cached.key == key { return cached.value }
        readModelBuildCounts.allowance &+= 1
        let value = AllowanceCalculator.compute(plan: plan, payments: payments.countedTowardDailyNumber(cards: cards), bills: bills, now: now, calendar: calendar, rates: rates)
        allowanceCache = (key, value)
        return value
    }

    /// Only reserve unpaid occurrences between the original and hypothetical
    /// boundaries. Materialized copies stay out of the ledger.
    func delayedBillCost(days: Int) -> Int? {
        guard hasActivatedBudget, (0...14).contains(days) else { return nil }
        if days == 0 { return 0 }
        let (plan, bills, calendar, rates) = (self.plan, self.bills, self.calendar, self.rates)
        if let cache = delayedBillsCache, cache.revision == revision, cache.delay == days { return cache.value }
        guard let end = calendar.date(byAdding: .day, value: days, to: plan.end) else { return nil }
        var total = 0
        for bill in CycleRoller.materialize(bills, before: end, calendar: calendar)
            where !bill.isPaid && bill.dueDate >= plan.end && bill.dueDate < end {
            if bill.isValuationPending(planCurrency: plan.currencyCode),
               rates?.convert(bill.amount, to: plan.currencyCode) == nil {
                delayedBillsCache = (revision, days, nil)
                return nil
            }
            let units = bill.reservedUnits(in: plan.currencyCode, rates: rates)
            let sum = total.addingReportingOverflow(units)
            guard units >= 0, !sum.overflow else {
                delayedBillsCache = (revision, days, nil)
                return nil
            }
            total = sum.partialValue
        }
        delayedBillsCache = (revision, days, total)
        return total
    }

    /// Separate from the active budget. No prospective income is credited.
    func cashFlowScenario(days: Int) -> CashFlowScenario? {
        let interval = Self.performanceSignposter.beginInterval("CashFlowScenarioBuild", id: Self.performanceSignposter.makeSignpostID())
        defer { Self.performanceSignposter.endInterval("CashFlowScenarioBuild", interval) }
        guard !sharing.isActive, hasActivatedBudget, forecast.isReliable, !forecast.isEarlyGuess,
              (1...90).contains(days),
              let end = calendar.date(byAdding: .day, value: days + 1, to: startOfToday) else { return nil }
        // A future-dated ledger entry may overlap a scheduled bill/income.
        // Do not silently assume it is additional or already represented.
        guard !payments.contains(where: { $0.date >= effectiveDateCutoff && $0.date < end }) else { return nil }
        let spendable = cards.filter { $0.isActive && $0.isSpendable }
        guard !spendable.isEmpty else { return nil }
        var opening = 0
        var converted = false
        for card in spendable {
            let value = balanceValuation(of: card)
            guard !value.hasOverflowed else { return nil }
            let money: Money
            if card.currencyCode == currencyCode { money = value.balance }
            else {
                guard let result = rates?.convert(value.balance, to: currencyCode) else { return nil }
                converted = true
                money = result
            }
            let sum = opening.addingReportingOverflow(money.minorUnits)
            guard !sum.overflow else { return nil }
            opening = sum.partialValue
        }
        return CashFlowScenario.compute(opening: opening, pace: forecast.everydayPace, bills: bills,
            incomes: recurringIncomes, cards: cards, currency: currencyCode, today: startOfToday,
            days: days, calendar: calendar, rates: rates, openingUsesConversion: converted)
    }

    var forecast: PaydayForecast {
        let rates = self.rates
        let (plan, payments, bills, now, calendar) = (self.plan, self.payments, self.bills, self.now, self.calendar)
        let key = financialReadCacheKey
        if let cached = forecastCache, cached.key == key { return cached.value }
        readModelBuildCounts.forecast &+= 1
        let value = PaydayForecast.compute(plan: plan, payments: payments.countedTowardDailyNumber(cards: cards), bills: bills, now: now, calendar: calendar, rates: rates)
        forecastCache = (key, value)
        return value
    }

    var startOfToday: Date { calendar.startOfDay(for: now) }

    var daysUntilPayday: Int {
        AllowanceCalculator.daysLeft(from: startOfToday, to: plan.end, calendar: calendar)
    }

    /// Next three unpaid bills, soonest first.
    var upcomingBills: [Bill] {
        Array(bills.filter { !$0.isPaid }.sorted { $0.dueDate < $1.dueDate }.prefix(3))
    }

    var billsThisPeriod: [Bill] {
        let (bills, plan) = (self.bills, self.plan)
        if let cached = billsThisPeriodCache,
           cached.billsRevision == billsRevision,
           cached.planRevision == planRevision {
            return cached.value
        }
        let value = bills.filter { $0.dueDate < plan.end && (!$0.isPaid || plan.contains($0.dueDate) || $0.paidOn.map { plan.contains($0) } == true) }.sorted { $0.dueDate < $1.dueDate }
        billsThisPeriodCache = (billsRevision, planRevision, value)
        return value
    }

    func todaysPayments(for filter: CardFilter) -> [Payment] {
        let (payments, now, calendar) = (self.payments, self.now, self.calendar)
        if let cached = todaysPaymentsCache,
           cached.paymentsRevision == paymentsRevision,
           cached.clockRevision == clockRevision,
           let value = cached.values[filter] {
            return value
        }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        let value = payments
            .filter { $0.date >= today && $0.date < tomorrow && filter.includes($0) }
            .newestFirst()
        if todaysPaymentsCache?.paymentsRevision != paymentsRevision || todaysPaymentsCache?.clockRevision != clockRevision {
            todaysPaymentsCache = (paymentsRevision, clockRevision, [:])
        }
        todaysPaymentsCache?.values[filter] = value
        return value
    }

    /// O(1) daily allowance preview during 120 Hz Plan split drags.
    func previewDailyAmount(setAside: Int) -> Int {
        let rates = self.rates
        let (plan, payments, bills, now, calendar) = (self.plan, self.payments, self.bills, self.now, self.calendar)
        let clamped = min(max(0, setAside), maxSetAside)
        let basis: AllowancePreviewBasis?
        let key = financialReadCacheKey
        if let cached = allowancePreviewBasisCache, cached.key == key {
            basis = cached.value
        } else {
            let computed = AllowanceCalculator.previewBasis(plan: plan, payments: payments.countedTowardDailyNumber(cards: cards), bills: bills, now: now, calendar: calendar, rates: rates)
            readModelBuildCounts.preview &+= 1
            allowancePreviewBasisCache = (key, computed)
            basis = computed
        }
        if let basis {
            return basis.dailyAmount(setAside: clamped)
        }
        var preview = plan
        preview.setAside = clamped
        return AllowanceCalculator.compute(plan: preview, payments: payments.countedTowardDailyNumber(cards: cards), bills: bills, now: now, calendar: calendar, rates: rates).dailyAmount
    }

    /// Bills due this period, in plan-currency minor units.
    var billsTotalThisPeriod: Int {
        billsThisPeriod.map { $0.reservedUnits(in: currencyCode, rates: rates, unresolvedHold: max(0, plan.spendable)) }.clampedSum
    }

    /// The most Plan's split can put aside: what isn't already billed or spent.
    var maxSetAside: Int {
        let rates = self.rates
        let (plan, payments, bills) = (self.plan, self.payments, self.bills)
        _ = (now, calendar)
        let key = financialReadCacheKey
        if let cached = maxSetAsideCache, cached.key == key { return cached.value }
        readModelBuildCounts.reserveCap &+= 1
        let value = reserveCap(plan: plan, payments: payments, bills: bills, rates: rates)
        maxSetAsideCache = (key, value)
        return value
    }

    func reserveCap(plan: SpendingPlan, payments: [Payment], bills: [Bill], rates: RateTable?) -> Int {
        let out = periodOutgoings(plan: plan, payments: payments, bills: bills, rates: rates)
        return max(0, plan.limit.minorUnits.subtractingClamped(out.bills).subtractingClamped(out.spent))
    }

    /// This period's money less its bills and everyday spending, before any
    /// set-aside. Below zero, the bills are not covered: by that much.
    var uncommitted: Int {
        let out = periodOutgoings(plan: plan, payments: payments, bills: bills, rates: rates)
        return plan.limit.minorUnits.subtractingClamped(out.bills).subtractingClamped(out.spent)
    }

    /// What has already come out of this period's money: its bills, paid or not,
    /// and everyday spending. Your plan shows both, so its sum meets Plan's card.
    func periodOutgoings(plan: SpendingPlan, payments: [Payment], bills: [Bill], rates: RateTable?) -> (bills: Int, spent: Int) {
        let billed = bills.filter { $0.dueDate < plan.end && (!$0.isPaid || plan.contains($0.dueDate) || $0.paidOn.map { plan.contains($0) } == true) }
            .map { $0.reservedUnits(in: plan.currencyCode, rates: rates, unresolvedHold: max(0, plan.spendable)) }
            .clampedSum
        let cutoff = effectiveDateCutoff
        let everyday = payments.countedTowardDailyNumber(cards: cards).filter { plan.contains($0.date) && $0.date < cutoff && $0.isSpending && $0.isEveryday }
            .map { $0.allowanceUnits(in: plan.currencyCode, rates: rates, unresolvedHold: max(0, plan.limit.minorUnits)) }
            .clampedSum
        return (billed, everyday)
    }

    func spent(on category: SpendCategory) -> Int {
        let (plan, payments) = (self.plan, self.payments)
        let cutoff = effectiveDateCutoff
        if let cached = categorySpentCache,
           cached.paymentsRevision == paymentsRevision,
           cached.planRevision == planRevision,
           cached.cutoff == cutoff {
            return cached.value[category] ?? 0
        }
        var totals: [SpendCategory: Int] = [:]
        for payment in payments where payment.date < cutoff && plan.contains(payment.date) && payment.isSpending {
            if payment.categoryAllocations == nil {
                // Preserve the existing single-category hot path.
                totals[payment.category, default: 0] = totals[payment.category, default: 0].addingClamped(payment.planAmount.minorUnits)
            } else if let value = EverydayInsights.frozenValue(payment, currency: plan.currencyCode) {
                for portion in payment.categoryUnits(total: value) {
                    totals[portion.category, default: 0] = totals[portion.category, default: 0].addingClamped(portion.minorUnits)
                }
            }
        }
        categorySpentCache = (paymentsRevision, planRevision, cutoff, totals)
        return totals[category] ?? 0
    }

    var spendingAnomalies: [SpendingAnomalyDetector.Insight] {
        let rates = self.rates
        let (plan, payments, bills, now, calendar) = (self.plan, self.payments, self.bills, self.now, self.calendar)
        _ = rates
        let key = financialReadCacheKey
        if let cached = spendingAnomaliesCache, cached.key == key { return cached.value }
        readModelBuildCounts.anomalies &+= 1
        let value = SpendingAnomalyDetector.detect(
            payments: payments,
            bills: bills,
            plan: plan,
            allowance: availableAllowance,
            now: now,
            calendar: calendar,
            forecast: availableForecast
        )
        spendingAnomaliesCache = (key, value)
        return value
    }

    func balance(of card: Card) -> Money {
        balanceValuation(of: card).balance
    }

    /// Retain uncertainty from each intermediate sum rather than mistaking a
    /// saturated account value for an exact balance in downstream totals.
    func balanceValuation(of card: Card) -> (balance: Money, hasOverflowed: Bool) {
        let movements = paymentMovements
        let movement = movements.totals[card.id] ?? 0
        let corrections = card.balanceAdjustments ?? []
        var overflowed = movements.overflowed.contains(card.id)
        func add(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, didOverflow) = lhs.addingReportingOverflow(rhs)
            if didOverflow {
                overflowed = true
                return lhs.addingClamped(rhs)
            }
            return sum
        }
        var total = add(card.openingBalance, movement)
        if !corrections.isEmpty {
            let cutoff = effectiveDateCutoff
            var adjustment = 0
            for correction in corrections where correction.date < cutoff {
                adjustment = add(adjustment, correction.delta.minorUnits)
            }
            total = add(total, adjustment)
        }
        return (Money(minorUnits: total, currencyCode: card.currencyCode), overflowed)
    }

    /// Each card's payments added up, in one pass over all payments rather than one
    /// pass per card. In the card's own currency (payments are typed in it).
    /// Keyed on `paymentsRevision` and the day, so FX/bill/plan changes reuse cached
    /// balances while a payment dated tomorrow still lands at midnight.
    private var paymentMovements: (totals: [Card.ID: Int], overflowed: Set<Card.ID>) {
        let payments = self.payments
        let cutoff = effectiveDateCutoff
        if let cached = balancesCache, cached.paymentsRevision == paymentsRevision, cached.cutoff == cutoff {
            return (cached.value, cached.overflowed)
        }
        var totals: [Card.ID: Int] = [:]
        var overflowed = Set<Card.ID>()
        for payment in payments where payment.date < cutoff {
            payment.accumulateMovements(into: &totals, overflowed: &overflowed)
        }
        balancesBuildCount &+= 1
        balancesCache = (paymentsRevision, cutoff, totals, overflowed)
        return (totals, overflowed)
    }

    /// The stack's tiles: the money you can spend first, then each card.
    ///
    /// The total covers the cards you live on, and counts no card below zero.
    /// What you owe on a credit card is an obligation, not negative cash, so
    /// netting it off made the top tile show less than the single card under it.
    /// Debt against what you own is a different question, and Your total answers it.
    ///
    /// `CycleRoller.spendableCash` clamps the total instead of each card, on
    /// purpose: an overdrawn current account really does leave less to share out
    /// between now and payday, and the daily number should take the cautious read.
    var cardSummaries: [CardSummary] {
        cardSummaries(locale: AppLanguage.activeEffectiveLocale())
    }

    func cardSummaries(locale: Locale) -> [CardSummary] {
        var total = 0
        var convertedAny = false
        var missing = 0
        // A single balance per card, including dated corrections. The same
        // result feeds the aggregate, debt count, caption and individual tile.
        let entries = cards.map { (card: $0, balance: availableBalance(of: $0)) }
        var missingBalance = !hasActivatedBudget
        var trackedCount = 0
        var owingCount = 0
        for (card, balance) in entries where card.isActive {
            guard card.isSpendable else { trackedCount += 1; continue }
            guard let balance else { missingBalance = true; continue }
            if balance.isNegative { owingCount += 1 }
            if card.currencyCode == currencyCode {
                total = total.addingClamped(max(0, balance.minorUnits))
            } else if let converted = toPlanCurrency(balance) {
                total = total.addingClamped(max(0, converted.minorUnits))
                convertedAny = true
            } else {
                missing += 1
            }
        }
        let caption: String? = if missingBalance {
            AppLanguage.localized("Unavailable", locale: locale)
        } else if missing > 0 {
            inflected("^[\(missing) card](inflect: true) waiting for rates", locale: locale)
        } else if owingCount > 0 {
            inflected("What you owe on ^[\(owingCount) card](inflect: true) isn't taken off", locale: locale)
        } else if trackedCount > 0 {
            inflected("^[\(trackedCount) card](inflect: true) tracked but not counted", locale: locale)
        } else if convertedAny {
            AppLanguage.localized("Across your cards, at today's rate", locale: locale)
        } else {
            AppLanguage.localized("Across the cards you live on", locale: locale)
        }
        let all = CardSummary(
            id: .all,
            name: AppLanguage.localized("To spend", locale: locale),
            balance: Money(minorUnits: total, currencyCode: currencyCode),
            tint: .ink,
            lastFour: nil,
            caption: caption,
            isBalanceAvailable: !missingBalance
        )
        return [all] + entries.map { card, balance in
            CardSummary(
                id: .card(card.id),
                name: card.name,
                balance: balance ?? .zero(card.currencyCode),
                tint: card.tint,
                lastFour: card.lastFour,
                // A card you don't live on still shows its money, and a card in
                // the red shows what it is. Neither is "money you have".
                caption: balance.flatMap { cardCaption(for: card, balance: $0, locale: locale) },
                isSpendable: card.isSpendable,
                isBalanceAvailable: balance != nil
            )
        }
    }

    /// O(1) card lookup backed by a `cardsRevision`-keyed dictionary.
    func card(id: Card.ID) -> Card? {
        let cards = self.cards
        if let cached = cardsByIDCache, cached.cardsRevision == cardsRevision {
            return cached.value[id]
        }
        var map: [Card.ID: Card] = [:]
        map.reserveCapacity(cards.count)
        for card in cards {
            if map[card.id] == nil { map[card.id] = card }
        }
        cardsByIDCache = (cardsRevision, map)
        return map[id]
    }

    /// What sits under a card's balance in the stack. `nil` keeps the tile's own
    /// default, "Money you have", which is true only of a card in credit.
    private func cardCaption(for card: Card, balance: Money, locale: Locale) -> String? {
        if balance.isNegative { return AppLanguage.localized("Money you owe", locale: locale) }
        if !card.isSpendable { return AppLanguage.localized("Tracked, not spent from", locale: locale) }
        return nil
    }
}
