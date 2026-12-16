import Foundation
import Observation

@MainActor
@Observable
final class OnboardingModel {
    private(set) var step: OnboardingStep = .welcome {
        didSet {
            guard step != oldValue else { return }
            visitID = UUID()
            if tracksHandoffs { handoffVisit = visitID }
        }
    }
    private(set) var visitID = UUID()
    /// Only a mounted OnboardingFlow owns a visual handoff. Model-only demos
    /// and tests retain their existing navigation semantics.
    @ObservationIgnored private var tracksHandoffs = false
    private(set) var handoffVisit: UUID?
    var isHandoffInProgress: Bool { handoffVisit != nil }

    func enableAnimatedHandoffs() {
        tracksHandoffs = true
    }

    /// A cancelled or obsolete animation may not unlock a newer visit.
    func completeHandoff(visit: UUID) {
        guard handoffVisit == visit else { return }
        handoffVisit = nil
    }
    /// Drives the push direction of the step transition.
    private(set) var isMovingBack = false

    // MARK: Card

    /// Card names for the phone's region, then Cash.
    private(set) var banks: [BankSuggestion]
    private let bankRegion: Locale.Region?
    private var pickedBank = false
    var cardName: String
    var cardTint: Card.Tint
    var balance: AmountInput
    var includePrimary = true
    var additional: [Card] = []
    private(set) var usesCombinedBalance = false

    /// An unentered primary account is only a placeholder when other accounts exist.
    var omitsPrimary: Bool { !usesCombinedBalance && !hasEnteredBalance && !additional.isEmpty }
    var hasConfiguredBalance: Bool { hasEnteredBalance || omitsPrimary }
    var hasBudgetAccount: Bool {
        (!omitsPrimary && includePrimary) || additional.contains(where: \.isSpendable)
    }
    var canUseCombinedBalance: Bool { !additional.contains(where: \.isSpendable) }

    /// The caller explicitly confirms replacing the amount before switching modes.
    /// Never merge individual balances automatically or discard another account.
    @discardableResult
    func setCombinedBalance(_ enabled: Bool) -> Bool {
        guard enabled != usesCombinedBalance else { return true }
        guard !enabled || canUseCombinedBalance else { return false }
        usesCombinedBalance = enabled
        includePrimary = true
        balance = AmountInput(fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode))
        cardName = AppLanguage.localized(enabled ? "Combined balance" : "Everyday")
        cardTint = .violet
        pickedBank = false
        return true
    }
    var reserve = 0
    var spendableCash: Int {
        additional.filter(\.isSpendable).reduce(includePrimary && !omitsPrimary ? balance.minorUnits : 0) {
            $0.addingClamped($1.openingBalance)
        }
    }
    var available: Int { available(afterReserving: reserve) }

    /// The reserve editor previews a draft without changing the onboarding
    /// checkpoint or implying that bills and the planning date are known.
    func available(afterReserving amount: Int) -> Int {
        spendableCash.subtractingClamped(amount)
    }
    var shortfall: Int { max(0, billsTotal.subtractingClamped(available)) }
    var saveFailed = false
    private var completed = false
    private var monthlyAnchor: Int?
    var hasEnteredBalance: Bool { balance.text.contains(where: { $0.isNumber }) }

    /// Starts from the phone's region. Changing it clears the amounts typed in the old one.
    var currencyCode: String {
        didSet {
            guard currencyCode != oldValue else { return }
            balance = AmountInput(fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode))
            bills.removeAll()
            billsDeferred = false
            additional.removeAll()
            reserve = 0
        }
    }
    /// Kept across going back, so the first payment stays on the same card.
    let cardID = UUID()

    // MARK: Payday

    /// Picking a rhythm suggests the next payday; the calendar can then change it.
    var rhythm: PayRhythm = .changes {
        didSet {
            guard rhythm != oldValue else { return }
            monthlyAnchor = nil
            nextPayday = rhythm == .monthly
                ? rhythm.nextPayday(after: today, lastCycleDays: 30, calendar: calendar)
                : calendar.date(byAdding: .day, value: rhythm.defaultDaysToPayday, to: today) ?? nextPayday
        }
    }
    /// The next actual date and subsequent recurrence are separate choices.
    func setRhythmPreservingDate(_ newRhythm: PayRhythm) {
        guard rhythm != newRhythm else { return }
        let chosenDate = nextPayday
        rhythm = newRhythm
        nextPayday = chosenDate
    }

    func chooseMonthlyDay(_ day: Int) {
        guard (1...31).contains(day), let month = calendar.dateInterval(of: .month, for: today) else { return }
        if rhythm != .monthly { rhythm = .monthly }
        func boundary(_ start: Date) -> Date {
            let count = calendar.range(of: .day, in: .month, for: start)?.count ?? 28
            return calendar.date(byAdding: .day, value: min(day, count) - 1, to: start) ?? tomorrow
        }
        let candidate = boundary(month.start)
        nextPayday = candidate > today ? candidate : boundary(month.end)
        monthlyAnchor = day
    }

    var nextPayday: Date {
        didSet {
            // Changing a plan boundary never changes an obligation's actual date.
            // Preview/ledger calculations decide which occurrences fall in the cycle.
            if nextPayday != oldValue { monthlyAnchor = nil }
        }
    }

    // MARK: Bills

    private(set) var bills: [BillDraft] = []
    private(set) var billsDeferred = false

    // MARK: First payment and Pro

    private(set) var firstPayment: ExamplePayment?
    private(set) var spokenFirstPayments: [Payment] = []

    var hasFirstPayment: Bool { firstPayment != nil || !spokenFirstPayments.isEmpty }
    /// The plan picked on the Pro screen.
    var trialProductID = PurchaseManager.yearlyID
    /// True while a purchase sheet is up, so the button can't be double-tapped.
    var isPurchasing = false

    var now: Date
    let calendar: Calendar

    init(
        now: Date = .now,
        calendar: Calendar = .current,
        region: Locale.Region? = Locale.current.region,
        currencyCode: String = Locale.current.currency?.identifier ?? "USD"
    ) {
        self.now = now
        self.calendar = calendar
        self.currencyCode = currencyCode
        bankRegion = region
        let banks = BankSuggestion.suggestions(for: region)
        self.banks = banks
        cardName = AppLanguage.localized("Everyday")
        cardTint = .violet
        balance = AmountInput(fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode))
        let start = calendar.startOfDay(for: now)
        nextPayday = PayRhythm.changes.nextPayday(after: start, lastCycleDays: 30, calendar: calendar)
        #if DEBUG
        // CI screenshots: -screenshotOnboardingStep trial opens on that step.
        if let name = UserDefaults.standard.string(forKey: "screenshotOnboardingStep"),
           let jump = OnboardingStep.allCases.first(where: { "\($0)" == name }) {
            step = jump
            // Steps after Card need a balance and bills to show anything real: without
            // them the reveal can only be photographed as "bills are more than your money".
            if jump > .card {
                let unit = minorUnitScale
                let largeAmount = UserDefaults.standard.bool(forKey: "screenshotLargeOnboardingAmount")
                balance = AmountInput(money: money((largeAmount ? 254_809 : 1_240) * unit))
                for (preset, whole) in zip(presetsNotAdded, largeAmount ? [5_000, 0] : [550, 45]) {
                    guard whole > 0 else { continue }
                    var bill = draft(for: preset)
                    bill.amount = whole * unit
                    save(bill)
                }
            }
        }
        #endif
    }

    var today: Date { calendar.startOfDay(for: now) }

    var tomorrow: Date { calendar.date(byAdding: .day, value: 1, to: today) ?? today }

    /// Keeps dates fresh if onboarding stays open across midnight.
    func syncClock(to date: Date) {
        now = date
        if nextPayday < tomorrow {
            nextPayday = tomorrow
        }
    }

    // Store a protected checkpoint separately from the ledger. Never persist
    // file-picker URLs, simulated expenses, permission state or purchase state.
    private struct Draft: Codable {
        let step: Int
        let primary: Card
        let balanceText: String
        let additional: [Card]
        let reserve: Int
        let rhythm: PayRhythm
        let nextPayday: Date
        let anchor: Int?
        let bills: [BillDraft]
        let billsDeferred: Bool?
        let usesCombinedBalance: Bool?
    }

    func checkpoint(at url: URL) throws {
        guard !completed, step <= .reveal else { return }
        let value = Draft(step: step.rawValue, primary: startingCard, balanceText: balance.text,
                          additional: additional, reserve: reserve, rhythm: rhythm,
                          nextPayday: nextPayday, anchor: monthlyAnchor, bills: bills,
                          billsDeferred: billsDeferred, usesCombinedBalance: usesCombinedBalance)
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    @discardableResult
    func resume(at url: URL) -> Bool {
        guard step == .welcome, let data = try? Data(contentsOf: url),
              let draft = try? JSONDecoder().decode(Draft.self, from: data),
              let savedStep = OnboardingStep(rawValue: draft.step), savedStep <= .reveal,
              draft.reserve >= 0, draft.primary.openingBalance >= 0,
              draft.balanceText.count <= AmountInput.maxWholeDigits + 10,
              draft.balanceText.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              Set(draft.additional.map(\.id)).count == draft.additional.count,
              draft.additional.allSatisfy({ $0.currencyCode == draft.primary.currencyCode && $0.openingBalance >= 0 }),
              Set(draft.bills.map(\.id)).count == draft.bills.count,
              draft.bills.allSatisfy({ $0.amount > 0 }) else { return false }
        currencyCode = draft.primary.currencyCode
        cardName = draft.primary.name
        cardTint = draft.primary.tint
        pickedBank = true
        balance = AmountInput(fractionDigits: balance.fractionDigits, text: draft.balanceText)
        includePrimary = draft.primary.isSpendable
        additional = draft.additional
        usesCombinedBalance = (draft.usesCombinedBalance ?? false) && draft.primary.isSpendable && canUseCombinedBalance
        reserve = draft.reserve
        rhythm = draft.rhythm
        nextPayday = max(tomorrow, draft.nextPayday)
        monthlyAnchor = draft.nextPayday < tomorrow ? nil : draft.anchor
        for bill in draft.bills { save(bill) }
        billsDeferred = (draft.billsDeferred ?? false) && bills.isEmpty
        step = draft.nextPayday < tomorrow && savedStep > .payday ? .payday : savedStep
        return true
    }

    // MARK: Navigation

    var canGoBack: Bool {
        switch step {
        case .welcome, .firstPayment: false
        default: step.previous != nil
        }
    }

    var canContinue: Bool {
        switch step {
        case .card:
            hasConfiguredBalance && reserve <= spendableCash
                && (omitsPrimary || !cardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && (!usesCombinedBalance || (includePrimary && canUseCombinedBalance))
        case .reveal: !completed && reserve <= spendableCash
        default: true
        }
    }

    func next() { _ = next(at: .now) }

    @discardableResult
    func next(beforeAdvance: (() -> Void)? = nil, at now: ContinuousClock.Instant) -> Bool {
        guard canContinue, let next = step.next, settled(at: now) else { return false }
        if step == .bills { billsDeferred = false }
        beforeAdvance?()
        isMovingBack = false
        step = next
        return true
    }

    /// Deferral is different from confirming there are no bills this period.
    @discardableResult
    func deferBills(at now: ContinuousClock.Instant = .now) -> Bool {
        guard step == .bills, bills.isEmpty else { return false }
        return next(beforeAdvance: { self.billsDeferred = true }, at: now)
    }

    /// A permission result belongs only to the visit that requested it.
    @discardableResult
    func completeReminderRequest(visit: UUID, at now: ContinuousClock.Instant = .now) -> Bool {
        guard step == .reminders, visitID == visit else { return false }
        return next(at: now)
    }

    /// Commit only once the transition has been accepted.
    @discardableResult
    func finishReveal(in store: MoneyStore, at now: ContinuousClock.Instant = .now) -> Bool {
        guard step == .reveal, !store.isWriteBlocked else { return false }
        guard canContinue, settled(at: now) else { return false }
        completed = commit(to: store)
        saveFailed = !completed
        return completed
    }

    func back() { back(at: .now) }

    func back(at now: ContinuousClock.Instant) {
        guard !isHandoffInProgress, !completed, canGoBack, let previous = step.previous else { return }
        if isMovingBack, !settled(at: now) { return }
        lastMove = now
        isMovingBack = true
        step = previous
    }

    /// The last step change. A second tap during the push is ignored, so a double tap
    /// can't skip a screen (for example straight past the first payment).
    @ObservationIgnored private var lastMove: ContinuousClock.Instant?

    private func settled(at now: ContinuousClock.Instant = .now) -> Bool {
        guard !isHandoffInProgress else { return false }
        if let lastMove, now - lastMove < .milliseconds(350) { return false }
        lastMove = now
        return true
    }

    /// Steps whose arrival motion has played (Card's stack rising, Payday's calendar
    /// opening). Going back shows them settled: an introduction plays once.
    @ObservationIgnored private var introduced: Set<OnboardingStep> = []

    /// True the first time it's asked for `step`, false after.
    func isFirstVisit(_ step: OnboardingStep) -> Bool {
        introduced.insert(step).inserted
    }

    /// From the number screen when bills are more than the money.
    func goToCards() {
        guard step == .reveal, !isHandoffInProgress else { return }
        lastMove = .now
        isMovingBack = true
        step = .card
    }

    func goToPayday() {
        guard step == .reveal, !isHandoffInProgress else { return }
        lastMove = .now
        isMovingBack = true
        step = .payday
    }

    func goToBills() {
        guard step == .reveal, !isHandoffInProgress else { return }
        lastMove = ContinuousClock.now
        isMovingBack = true
        step = .bills
    }

    func markCardNamed() { pickedBank = true }

    func refreshBanks(locale: Locale) {
        banks = BankSuggestion.suggestions(for: bankRegion, locale: locale)
        if !pickedBank {
            cardName = AppLanguage.localized(usesCombinedBalance ? "Combined balance" : "Everyday", locale: locale)
            cardTint = .violet
        }
    }

    func pickBank(_ bank: BankSuggestion) {
        guard !usesCombinedBalance else { return }
        pickedBank = true
        cardName = bank.name
        cardTint = bank.tint
    }

    // MARK: Bills

    /// The bill already added for this preset, or a new one with a suggested date.
    func draft(for preset: BillPreset) -> BillDraft {
        bills.first { $0.preset == preset } ?? newBillDraft(for: preset)
    }

    /// A preset supplies a label and icon, never a uniqueness constraint.
    func newBillDraft(for preset: BillPreset) -> BillDraft {
        BillDraft(id: UUID(), preset: preset, amount: 0,
                  dueDate: suggestedDueDate(for: preset), recurrence: .monthly)
    }

    func save(_ draft: BillDraft) {
        guard draft.amount > 0 else { return }
        var draft = draft
        // Normalize time-of-day only. Never silently reschedule.
        draft.dueDate = calendar.startOfDay(for: draft.dueDate)
        billsDeferred = false
        if let index = bills.firstIndex(where: { $0.id == draft.id }) {
            bills[index] = draft
        } else {
            bills.append(draft)
        }
        bills.sort { $0.dueDate < $1.dueDate }
    }

    func remove(_ draft: BillDraft) {
        bills.removeAll { $0.id == draft.id }
    }

    func isAdded(_ draft: BillDraft) -> Bool {
        bills.contains { $0.id == draft.id }
    }

    var presetsNotAdded: [BillPreset] {
        BillPreset.allCases.filter { preset in !bills.contains { $0.preset == preset } }
    }

    /// Bills are due before payday, so the last possible date is the day before it.
    var lastDayBeforePayday: Date {
        max(today, calendar.date(byAdding: .day, value: -1, to: plan.end) ?? today)
    }

    private func suggestedDueDate(for preset: BillPreset) -> Date {
        let proposed = calendar.date(byAdding: .day, value: preset.dueOffsetDays, to: today) ?? today
        return proposed
    }

    // MARK: The real calculation

    var plan: SpendingPlan {
        let end = max(calendar.startOfDay(for: nextPayday), tomorrow)
        // The rhythm is what makes the next cycle open by itself, and the opening
        // cash is what the next one is worked out from.
        var result = SpendingPlan(
            limit: money(spendableCash),
            start: today,
            end: end,
            rhythm: rhythm,
            cycleOpeningCash: spendableCash,
            monthlyAnchorDay: rhythm == .monthly ? (monthlyAnchor ?? calendar.component(.day, from: end)) : nil
        )
        result.setAside = reserve > 0 ? reserve : nil
        return result
    }

    var plannedBills: [Bill] {
        bills.map { draft in
            Bill(
                id: draft.id,
                name: draft.displayName(),
                amount: money(draft.amount),
                dueDate: draft.dueDate,
                repeats: draft.resolvedRecurrence,
                systemImage: draft.preset.systemImage
            )
        }
    }

    // Long periods may contain multiple occurrences. Match the ledger,
    // which also keeps the next occurrence beyond the end for rollover.
    var previewBills: [BillDraft] {
        let end = plan.end
        let occurrences = CycleRoller.materialize(plannedBills, before: end, calendar: calendar)
        return bills.compactMap { draft in
            var total = draft
            total.amount = occurrences.filter { $0.recurringID == draft.id && $0.dueDate < end }
                .map { $0.amount.minorUnits }.clampedSum
            return total.amount > 0 ? total : nil
        }
    }

    var billsTotal: Int {
        previewBills.reduce(0) { $0.addingClamped($1.amount) }
    }

    var allowance: DailyAllowance {
        AllowanceCalculator.compute(plan: plan, payments: [],
                                    bills: CycleRoller.materialize(plannedBills, before: plan.end, calendar: calendar),
                                    now: now, calendar: calendar)
    }

    var daysToPayday: Int {
        AllowanceCalculator.daysLeft(from: today, to: plan.end, calendar: calendar)
    }

    var billsExceedMoney: Bool {
        allowance.dailyAmount <= 0
    }

    func money(_ minorUnits: Int) -> Money {
        Money(minorUnits: minorUnits, currencyCode: currencyCode)
    }

    /// Whole amounts without ".00"; cents only when there are some.
    func formatted(_ minorUnits: Int, locale: Locale = .current) -> String {
        money(minorUnits).formatted(locale: locale, showsFraction: minorUnits % minorUnitScale != 0)
    }

    private var minorUnitScale: Int {
        let digits = max(0, min(CurrencyInfo.fractionDigits(for: currencyCode), 9))
        var scale = 1
        for _ in 0..<digits { scale *= 10 }
        return scale
    }

    // MARK: First payment

    /// Coffee, a taxi and lunch, sized to this person's own daily number.
    var examples: [ExamplePayment] {
        let daily = Double(max(allowance.dailyAmount, 0))
        return [
            ExamplePayment(id: 0, note: AppLanguage.localized("Coffee"), category: .eatingOut, amount: rounded(daily * 0.06)),
            ExamplePayment(id: 1, note: AppLanguage.localized("Taxi home"), category: .transport, amount: rounded(daily * 0.09)),
            ExamplePayment(id: 2, note: AppLanguage.localized("Lunch"), category: .eatingOut, amount: rounded(daily * 0.15)),
        ]
    }

    /// A price people actually pay: 1,500 rather than 1,584. Never below one whole unit.
    private func rounded(_ minorUnits: Double) -> Int {
        let scale = Double(minorUnitScale)
        let whole = max(minorUnits / scale, 1)
        let step = max(pow(10, floor(log10(whole))) / 2, 1)
        let result = (whole / step).rounded() * step * scale
        guard result.isFinite, result < Double(Int.max) else { return Int.max }
        return max(minorUnitScale, Int(result))
    }

    /// A demo selection never writes or deletes transactions.
    func logExample(_ example: ExamplePayment) {
        firstPayment = example
    }

    /// Voice entries are real payments, not examples to be replaced by later taps.
    func recordSpokenPayments(in store: MoneyStore, excluding existingIDs: Set<Payment.ID>) {
        let saved = store.payments.filter { !existingIDs.contains($0.id) && $0.addedBy == nil }
        guard !saved.isEmpty else { return }
        spokenFirstPayments.append(contentsOf: saved.filter { payment in
            !spokenFirstPayments.contains(where: { $0.id == payment.id })
        })
        store.clearUndo()
    }

    // MARK: Finish

    var startingCard: Card {
        Card(id: cardID, name: cardName, currencyCode: currencyCode, tint: cardTint, openingBalance: balance.minorUnits, isSpendable: includePrimary)
    }

    @discardableResult
    func commit(to store: MoneyStore) -> Bool {
        guard !usesCombinedBalance || (includePrimary && canUseCombinedBalance) else { return false }
        let accounts = omitsPrimary ? additional : [startingCard] + additional
        guard let first = accounts.first(where: \.isSpendable) ?? accounts.first else { return false }
        // Retain original account order for the standard path; omit only an unused
        // placeholder. Store.start chooses the first included account as default.
        let primary = omitsPrimary ? first : startingCard
        let rest = accounts.filter { $0.id != primary.id }
        guard store.start(with: plan, bills: plannedBills, card: primary, additional: rest) else { return false }
        firstPayment = nil
        spokenFirstPayments = []
        return true
    }
}
