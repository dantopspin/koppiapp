import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FinancialCorrectnessTests {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }

    private var start: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    private var now: Date { start.addingTimeInterval(86_400) }
    private var end: Date { start.addingTimeInterval(7 * 86_400) }

    private func gbp(_ units: Int) -> Money { Money(minorUnits: units, currencyCode: "GBP") }
    private func eur(_ units: Int) -> Money { Money(minorUnits: units, currencyCode: "EUR") }
    private func card(_ name: String = "Bank", currency: String = "GBP", balance: Int = 100_000, spendable: Bool = true) -> Card {
        Card(name: name, currencyCode: currency, tint: .violet, openingBalance: balance, isSpendable: spendable)
    }

    private func store(cards: [Card], payments: [Payment] = [], bills: [Bill] = []) -> MoneyStore {
        let plan = SpendingPlan(limit: gbp(100_000), start: start, end: end, rhythm: .weekly, cycleOpeningCash: 100_000)
        let value = MoneyStore(snapshot: MoneySnapshot(cards: cards, payments: payments, bills: bills, plan: plan, checkItems: []), now: now, calendar: calendar)
        value.rates = nil
        return value
    }

    @Test func accountMovementOverflowSurvivesLaterOffsetsAndCacheInvalidation() {
        let bank = card(balance: 0, spendable: false)
        let value = store(cards: [bank])
        value.payments = [
            Payment(kind: .moneyIn, amount: gbp(Int.max), category: .income, cardID: bank.id, date: now),
            Payment(kind: .moneyIn, amount: gbp(1), category: .income, cardID: bank.id, date: now),
            Payment(amount: gbp(1), category: .other, cardID: bank.id, date: now)
        ]
        let valuation = value.balanceValuation(of: bank)
        #expect(valuation.hasOverflowed)
        #expect(valuation.balance.minorUnits == Int.max - 1)
        let builds = value.balancesBuildCount
        #expect(value.netWorth.hasOverflowedTotals)
        #expect(value.balanceValuation(of: bank).hasOverflowed)
        #expect(value.balancesBuildCount == builds)
        value.payments = []
        #expect(!value.balanceValuation(of: bank).hasOverflowed)
        #expect(!value.netWorth.hasOverflowedTotals)
        #expect(value.balancesBuildCount == builds + 1)
    }

    @Test func openingAndCorrectionOverflowReachNetWorth() {
        var bank = card(balance: Int.max, spendable: false)
        let value = store(cards: [bank])
        value.payments = [
            Payment(kind: .moneyIn, amount: gbp(1), category: .income, cardID: bank.id, date: now)
        ]
        #expect(value.balanceValuation(of: bank).hasOverflowed)
        #expect(value.netWorth.hasOverflowedTotals)
        value.payments = []
        bank.openingBalance = 0
        bank.balanceAdjustments = [
            BalanceAdjustment(date: now, delta: gbp(Int.max), planDelta: nil),
            BalanceAdjustment(date: now, delta: gbp(1), planDelta: nil),
            BalanceAdjustment(date: now, delta: gbp(-1), planDelta: nil)
        ]
        value.cards = [bank]
        #expect(value.balanceValuation(of: bank).hasOverflowed)
        #expect(value.netWorth.hasOverflowedTotals)
        bank.balanceAdjustments = nil
        value.cards = [bank]
        #expect(!value.balanceValuation(of: bank).hasOverflowed)
        #expect(!value.netWorth.hasOverflowedTotals)
    }

    @Test func reconciliationRejectsUncertainBalancesEvenWhenTargetMatches() {
        let bank = card(balance: 0, spendable: false)
        let value = store(cards: [bank], payments: [
            Payment(kind: .moneyIn, amount: gbp(Int.max), category: .income, cardID: bank.id, date: now),
            Payment(kind: .moneyIn, amount: gbp(1), category: .income, cardID: bank.id, date: now),
            Payment(amount: gbp(1), category: .other, cardID: bank.id, date: now)
        ])
        let uncertain = value.balanceValuation(of: bank)
        #expect(uncertain.hasOverflowed)
        let priorCards = value.cards
        let priorPayments = value.payments
        let priorPlan = value.plan
        let priorBills = value.bills
        // Both a no-op and a nonzero correction from a saturated baseline are unsafe.
        for target in [uncertain.balance, gbp(0)] {
            #expect(value.reconciliationPreview(cardID: bank.id, target: target, baseline: uncertain.balance) == nil)
            #expect(!value.reconcileAccount(cardID: bank.id, actualBalance: target, expectedRecorded: uncertain.balance))
        }
        #expect(value.cards == priorCards)
        #expect(value.payments == priorPayments)
        #expect(value.plan == priorPlan)
        #expect(value.bills == priorBills)
    }

    @Test func reconciliationAllowsExactExtremeBalanceWithoutOverflow() {
        let bank = card(balance: Int.max, spendable: false)
        let value = store(cards: [bank])
        #expect(!value.balanceValuation(of: bank).hasOverflowed)
        #expect(value.reconciliationPreview(cardID: bank.id, target: gbp(Int.max), baseline: gbp(Int.max)) != nil)
        #expect(value.reconcileAccount(cardID: bank.id, actualBalance: gbp(Int.max), expectedRecorded: gbp(Int.max)))
        #expect(value.cards.first?.reconciliationCheckpoints?.last?.actualBalance == gbp(Int.max))
        #expect(value.cards.first?.balanceAdjustments == bank.balanceAdjustments)
    }

    @Test func reconciliationCheckpointsPersistWithoutChangingZeroDeltaLedgerAndRollbackOnFailure() throws {
        let bank = card(balance: 100_000, spendable: false)
        let value = store(cards: [bank])
        let prior = value.snapshot
        #expect(value.reconcileAccount(cardID: bank.id, actualBalance: gbp(100_000), note: "  Checked  ", expectedRecorded: gbp(100_000)))
        let checkpoint = try #require(value.cards.first?.reconciliationCheckpoints?.last)
        #expect(checkpoint.recordedBalance == gbp(100_000))
        #expect(checkpoint.actualBalance == gbp(100_000))
        #expect(checkpoint.note == "Checked")
        #expect(value.cards.first?.balanceAdjustments == bank.balanceAdjustments)
        #expect(value.payments == prior.payments)
        #expect(value.plan == prior.plan)
        #expect(value.bills == prior.bills)
        #expect(value.balance(of: try #require(value.cards.first)) == gbp(100_000))
        let restored = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(value.snapshot))
        #expect(restored.cards.first?.reconciliationCheckpoints == [checkpoint])
        #expect(!value.canChangeCurrency(of: try #require(value.cards.first)))

        // Editing account presentation must preserve historical confirmations.
        var edited = bank
        edited.name = "Renamed"
        #expect(value.upsertCard(edited))
        #expect(value.cards.first?.reconciliationCheckpoints == [checkpoint])

        let failing = MoneyStore(snapshot: prior, now: now, calendar: calendar,
            writer: SnapshotWriter(save: { _ in throw CocoaError(.fileWriteNoPermission) }))
        #expect(!failing.reconcileAccount(cardID: bank.id, actualBalance: gbp(100_000), expectedRecorded: gbp(100_000)))
        #expect(failing.cards == prior.cards)
        #expect(failing.payments == prior.payments)
        #expect(failing.plan == prior.plan)
        #expect(failing.bills == prior.bills)
    }

    @Test func nonzeroReconciliationRecordsObservationAndCorrectionTogether() throws {
        let bank = card(balance: 100_000, spendable: false)
        let value = store(cards: [bank])
        #expect(value.reconcileAccount(cardID: bank.id, actualBalance: gbp(90_000), expectedRecorded: gbp(100_000)))
        let updated = try #require(value.cards.first)
        let checkpoint = try #require(updated.reconciliationCheckpoints?.last)
        #expect(checkpoint.recordedBalance == gbp(100_000))
        #expect(checkpoint.actualBalance == gbp(90_000))
        #expect(updated.balanceAdjustments?.last?.delta == gbp(-10_000))
        #expect(value.payments.isEmpty)
        #expect(value.balance(of: updated) == gbp(90_000))
    }

    @Test func transferOverflowIsAttributedToTheCorrectAccount() {
        let bank = card(balance: 0, spendable: false)
        let savings = card("Savings", balance: 0, spendable: false)
        let transfer = Payment(kind: .move, amount: gbp(1), category: .other,
                               cardID: bank.id, date: now, destinationCardID: savings.id,
                               destinationAmount: gbp(1))
        var totals = [bank.id: 0, savings.id: Int.max]
        var overflowed = Set<Card.ID>()
        transfer.accumulateMovements(into: &totals, overflowed: &overflowed)
        #expect(overflowed == Set([savings.id]))
        #expect(totals[bank.id] == -1)
        #expect(totals[savings.id] == Int.max)
        totals = [bank.id: Int.min, savings.id: 0]
        overflowed = []
        transfer.accumulateMovements(into: &totals, overflowed: &overflowed)
        #expect(overflowed == Set([bank.id]))
        #expect(totals[bank.id] == Int.min)
        #expect(totals[savings.id] == 1)
    }

    @Test func missingRatesHoldBudgetAndCachedRatesValueObligations() {
        let bank = card(currency: "EUR")
        let value = store(cards: [bank])
        let bill = Bill(name: "Rent", amount: eur(2_000), dueDate: now, repeats: .monthly)
        var payment = Payment(amount: eur(1_000), category: .groceries, cardID: bank.id, date: now)
        payment.planAmount = gbp(0)
        let noRates = AllowanceCalculator.compute(plan: value.plan, payments: [payment], bills: [bill], now: now, calendar: calendar)
        #expect(noRates.isEstimate)
        #expect(noRates.remainingToday <= 0)
        #expect(bill.reservedUnits(in: "GBP", unresolvedHold: 100_000) == 100_000)
        let cached = RateTable(base: "GBP", rates: ["EUR": 2], updatedAt: start)
        let valued = AllowanceCalculator.compute(plan: value.plan, payments: [payment], bills: [bill], now: now, calendar: calendar, rates: cached)
        #expect(!valued.isEstimate)
        #expect(valued.spentToday == 500)
        #expect(valued.dailyAmount == AllowanceCalculator.divideRounded(99_000, by: valued.daysLeft))
    }

    @Test func payoffUpdatesBothLegsWithoutSpending() throws {
        let bank = card()
        let savings = card("Savings", balance: 20_000, spendable: false)
        let credit = card("Credit", balance: -15_000, spendable: false)
        let value = store(cards: [bank, savings, credit])
        let preset = try #require(value.creditCardPayoffPreset)
        #expect(preset.source.id == bank.id)
        #expect(preset.destination.id == credit.id)
        let move = Payment(kind: .move, amount: gbp(10_000), category: .other, cardID: bank.id, date: now, destinationCardID: credit.id, destinationAmount: gbp(10_000))
        let saved = value.save(move)
        #expect(saved)
        #expect(value.balance(of: bank).minorUnits == 90_000)
        #expect(value.balance(of: credit).minorUnits == -5_000)
        #expect(value.payments.filter(\.isSpending).isEmpty)
        #expect(value.plan.limit.minorUnits == 90_000)
    }

    @Test func rolloverIncomeCanBeLoggedOnce() throws {
        let bank = card()
        let income = Payment(kind: .moneyIn, amount: gbp(25_000), category: .income, cardID: bank.id, date: now)
        let value = store(cards: [bank], payments: [income])
        value.now = end.addingTimeInterval(86_400)
        let rolled = value.rollCyclesIfNeeded()
        #expect(rolled)
        #expect(value.paydayIncomeSuggestion == gbp(25_000))
        let eligible = try #require(value.paydayIncomeCard)
        let logged = value.logPaydayIncome(cardID: eligible.id, amount: gbp(25_000))
        #expect(logged)
        #expect(value.paydayIncomeSuggestion == nil)
        let repeated = value.logPaydayIncome(cardID: eligible.id, amount: gbp(25_000))
        #expect(!repeated)
    }

    @Test func paydayMissingCardAndDismissalPersist() throws {
        let bank = card()
        let income = Payment(kind: .moneyIn, amount: gbp(25_000), category: .income, cardID: bank.id, date: now)
        let value = store(cards: [bank], payments: [income])
        value.now = end.addingTimeInterval(86_400)
        let rolled = value.rollCyclesIfNeeded()
        #expect(rolled)
        let foreign = card("Euro", currency: "EUR")
        value.cards = [foreign]
        #expect(value.paydayIncomeCard == nil)
        let logged = value.logPaydayIncome(cardID: foreign.id, amount: gbp(25_000))
        #expect(!logged)
        value.dismissPaydayIncomeSuggestion()
        let data = try JSONEncoder().encode(value.snapshot)
        let restored = try JSONDecoder().decode(MoneySnapshot.self, from: data)
        #expect(restored.plan.pendingPaydayIncome == nil)
    }

    @Test func datedCorrectionCarriesAcrossRollover() throws {
        let bank = card()
        let value = store(cards: [bank])
        let corrected = value.setBankBalance(cardID: bank.id, balance: gbp(80_000))
        #expect(corrected)
        let updated = try #require(value.card(id: bank.id))
        #expect(updated.openingBalance == 100_000)
        #expect(updated.balanceAdjustments?.count == 1)
        #expect(value.balance(of: updated) == gbp(80_000))
        #expect(value.plan.limit == gbp(80_000))
        #expect(value.payments.isEmpty)
        value.now = end.addingTimeInterval(86_400)
        let rolled = value.rollCyclesIfNeeded()
        #expect(rolled)
        #expect(value.plan.limit == gbp(80_000))
        #expect(value.archivedCycles.last?.spent == gbp(0))
    }

    @Test func exactBillMatchAndUndo() throws {
        let bank = card()
        let bill = Bill(name: "Rent", amount: gbp(10_000), dueDate: now, repeats: .monthly)
        let value = store(cards: [bank], bills: [bill])
        let before = value.allowance.remainingToday
        let expense = Payment(amount: bill.amount, category: .bills, cardID: bank.id, date: now)
        let wrong = Payment(amount: eur(10_000), category: .bills, cardID: bank.id, date: now)
        #expect(value.matchingBills(for: wrong).isEmpty)
        #expect(value.matchingBills(for: expense).map(\.id) == [bill.id])
        let saved = value.saveMatchingBill(expense, billID: bill.id)
        #expect(saved)
        #expect(value.payments.first?.billID == bill.id)
        #expect(value.allowance.remainingToday == before)
        value.undoLastChange()
        #expect(value.payments.isEmpty)
        #expect(value.bills.first(where: { $0.id == bill.id })?.isPaid == false)
        #expect(value.allowance.remainingToday == before)
    }

    @Test func currentVersionDiskRoundTripAndLegacySevenDecode() throws {
        let bank = card()
        let value = store(cards: [bank])
        let corrected = value.setBankBalance(cardID: bank.id, balance: gbp(90_000))
        #expect(corrected)
        value.plan.pendingPaydayIncome = gbp(12_000)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try value.snapshot.save(in: folder)
        guard case .loaded(let restored) = MoneySnapshot.load(from: folder) else {
            Issue.record("Current snapshot failed to reload")
            return
        }
        #expect(restored.version == MoneySnapshot.currentVersion)
        #expect(restored.cards == value.cards)
        #expect(restored.plan == value.plan)
        let payment = Payment(amount: gbp(500), category: .groceries, cardID: bank.id, date: now)
        let legacy = MoneySnapshot(version: 7, cards: [bank], payments: [payment], bills: [], plan: SpendingPlan(limit: gbp(100_000), start: start, end: end), checkItems: [])
        let oldData = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: oldData)
        #expect(decoded.version == 7)
        #expect(decoded.cards == legacy.cards)
        #expect(decoded.payments == legacy.payments)
        #expect(decoded.plan == legacy.plan)
    }

    @Test func legacyWidgetAndEstimateRoundTrip() throws {
        var snapshot = WidgetSnapshot.placeholder
        snapshot.isEstimate = nil
        let oldData = try JSONEncoder().encode(snapshot)
        let old = try JSONDecoder().decode(WidgetSnapshot.self, from: oldData)
        #expect(old.isEstimate == nil)
        #expect(old.remainingToday == snapshot.remainingToday)
        snapshot.isEstimate = true
        let newData = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(WidgetSnapshot.self, from: newData)
        #expect(restored == snapshot)
    }

    @Test func reviewedTransferFeeLinkDoesNotPostAnotherMovement() throws {
        let source = card("Source")
        let target = card("Target")
        let transfer = Payment(kind: .move, amount: gbp(10_000), category: .other, cardID: source.id,
                               date: now, destinationCardID: target.id, destinationAmount: gbp(10_000))
        let fee = Payment(amount: gbp(250), category: .other, cardID: source.id, note: "Fee", date: now)
        let value = store(cards: [source, target], payments: [transfer, fee])
        let before = value.balance(of: source)
        let spent = value.allowance.spentToday
        #expect(value.setTransferFeeLink(for: fee, to: transfer, ledgerGeneration: value.ledgerGeneration))
        let linked = try #require(value.payments.first(where: { $0.id == fee.id }))
        #expect(value.linkedTransfer(for: linked) == transfer)
        #expect(value.payments.count == 2)
        #expect(value.balance(of: source) == before)
        #expect(value.balance(of: target) == gbp(110_000))
        #expect(value.allowance.spentToday == spent)
        #expect(spent == 250)
        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(value.snapshot))
        #expect(decoded.payments.first(where: { $0.id == fee.id })?.linkedTransferID == transfer.id)

        value.delete(transfer)
        #expect(value.payments.count == 1)
        #expect(value.linkedTransfer(for: linked) == nil)
        #expect(value.balance(of: source) == gbp(99_750))
        value.undoLastChange()
        #expect(value.linkedTransfer(for: linked) == transfer)
        #expect(value.balance(of: source) == before)
        #expect(value.setTransferFeeLink(for: linked, to: nil, ledgerGeneration: value.ledgerGeneration))
        #expect(value.payments.first(where: { $0.id == fee.id })?.linkedTransferID == nil)
        #expect(value.balance(of: source) == before)
    }

    @Test func transferFeeLinkRejectsStaleAndUnrelatedRecords() throws {
        let source = card("Source")
        let target = card("Target", currency: "EUR")
        let unrelated = card("Other")
        let transfer = Payment(kind: .move, amount: gbp(10_000), category: .other, cardID: source.id,
                               date: now, destinationCardID: target.id, destinationAmount: eur(12_000))
        let fee = Payment(amount: eur(200), category: .other, cardID: target.id, date: now)
        let wrong = Payment(amount: gbp(200), category: .other, cardID: unrelated.id, date: now)
        let value = store(cards: [source, target, unrelated], payments: [transfer, fee, wrong])
        let generation = value.ledgerGeneration
        #expect(!value.setTransferFeeLink(for: wrong, to: transfer, ledgerGeneration: generation))
        #expect(!value.setTransferFeeLink(for: fee, to: transfer, ledgerGeneration: UUID()))
        var stale = transfer
        stale.note = "Old"
        #expect(!value.setTransferFeeLink(for: fee, to: stale, ledgerGeneration: generation))
        #expect(value.setTransferFeeLink(for: fee, to: transfer, ledgerGeneration: generation))
        #expect(!value.setTransferFeeLink(for: fee, to: nil, ledgerGeneration: generation))
        let linked = try #require(value.payments.first(where: { $0.id == fee.id }))
        #expect(value.linkedTransfer(for: linked) == transfer)
        var forged = Payment(amount: eur(200), category: .other, cardID: target.id, date: now)
        forged.linkedTransferID = transfer.id
        #expect(!value.save(forged))
        #expect(value.payments.count == 3)
    }

    @Test func reviewedPartialRefundsRespectPurchaseCapAcrossCyclesWithoutPostingCredits() throws {
        let bank = card()
        let purchase = Payment(amount: gbp(10_000), category: .shopping, cardID: bank.id,
                               date: start.addingTimeInterval(-86_400))
        let first = Payment(kind: .moneyIn, amount: gbp(3_000), category: .refund, cardID: bank.id, date: now)
        let second = Payment(kind: .moneyIn, amount: gbp(7_000), category: .refund, cardID: bank.id, date: now)
        let excess = Payment(kind: .moneyIn, amount: gbp(1), category: .refund, cardID: bank.id, date: now)
        let value = store(cards: [bank], payments: [purchase, first, second, excess])
        let balance = value.balance(of: bank)
        let allowance = value.allowance.spentToday
        #expect(value.setRefundPurchaseLink(for: first, to: purchase, ledgerGeneration: value.ledgerGeneration))
        #expect(value.refundSummary(for: purchase)?.refunded == gbp(3_000))
        #expect(value.refundSummary(for: purchase)?.remaining == gbp(7_000))
        #expect(value.setRefundPurchaseLink(for: second, to: purchase, ledgerGeneration: value.ledgerGeneration))
        #expect(value.refundSummary(for: purchase)?.remaining == gbp(0))
        #expect(!value.setRefundPurchaseLink(for: excess, to: purchase, ledgerGeneration: value.ledgerGeneration))
        #expect(value.payments.count == 4)
        #expect(value.balance(of: bank) == balance)
        #expect(value.allowance.spentToday == allowance)
        let linked = try #require(value.payments.first(where: { $0.id == first.id }))
        let restored = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(value.snapshot))
        #expect(restored.payments.first(where: { $0.id == first.id })?.refundedPurchaseID == purchase.id)
        value.delete(purchase)
        #expect(value.linkedPurchase(for: linked) == nil)
        #expect(value.payments.count == 3)
        value.undoLastChange()
        #expect(value.linkedPurchase(for: linked) == purchase)
        #expect(value.balance(of: bank) == balance)
        #expect(value.setRefundPurchaseLink(for: linked, to: nil, ledgerGeneration: value.ledgerGeneration))
        #expect(value.refundSummary(for: purchase)?.remaining == gbp(3_000))
        #expect(value.balance(of: bank) == balance)
    }

    @Test func refundLinkRejectsWrongDirectionCurrencyAccountDateAndStaleReview() throws {
        let bank = card()
        let other = card("Other")
        let foreign = card("Foreign", currency: "EUR")
        let purchase = Payment(amount: gbp(1_000), category: .shopping, cardID: bank.id, date: now)
        let refund = Payment(kind: .moneyIn, amount: gbp(400), category: .refund, cardID: bank.id, date: now)
        let ordinaryIncome = Payment(kind: .moneyIn, amount: gbp(100), category: .income, cardID: bank.id, date: now)
        let early = Payment(kind: .moneyIn, amount: gbp(100), category: .refund, cardID: bank.id, date: start)
        let wrongAccount = Payment(kind: .moneyIn, amount: gbp(100), category: .refund, cardID: other.id, date: now)
        let wrongCurrency = Payment(kind: .moneyIn, amount: eur(100), category: .refund, cardID: foreign.id, date: now)
        let value = store(cards: [bank, other, foreign], payments: [purchase, refund, ordinaryIncome, early, wrongAccount, wrongCurrency])
        let generation = value.ledgerGeneration
        for invalid in [ordinaryIncome, early, wrongAccount, wrongCurrency] {
            #expect(!value.setRefundPurchaseLink(for: invalid, to: purchase, ledgerGeneration: generation))
        }
        var stale = purchase
        stale.note = "Changed"
        #expect(!value.setRefundPurchaseLink(for: refund, to: stale, ledgerGeneration: generation))
        #expect(!value.setRefundPurchaseLink(for: refund, to: purchase, ledgerGeneration: UUID()))
        #expect(value.setRefundPurchaseLink(for: refund, to: purchase, ledgerGeneration: generation))
        #expect(!value.setRefundPurchaseLink(for: refund, to: nil, ledgerGeneration: generation))
        var forged = Payment(kind: .moneyIn, amount: gbp(1), category: .refund, cardID: bank.id, date: now)
        forged.refundedPurchaseID = purchase.id
        #expect(!value.save(forged))
        let linked = try #require(value.payments.first(where: { $0.id == refund.id }))
        let bulk = value.bulkReassignCategoryDetailed(paymentIDs: [refund.id], to: .income)
        #expect(bulk.skipped == 1)
        #expect(value.payments.contains(linked))
        #expect(throws: (any Error).self) {
            try value.commitImportedPayments([forged])
        }
        var reduced = purchase
        reduced.amount = gbp(100)
        #expect(value.save(reduced))
        let edited = try #require(value.payments.first(where: { $0.id == purchase.id }))
        #expect(value.refundSummary(for: edited) == nil)
        #expect(value.linkedPurchase(for: linked) == nil)
        #expect(value.setRefundPurchaseLink(for: linked, to: nil, ledgerGeneration: value.ledgerGeneration))
    }

    @Test func finiteInstallmentScheduleConservesMinorUnitsAndNeverRenews() throws {
        let anchor = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 31)))
        let template = Bill(name: "Laptop", amount: gbp(10_001), dueDate: anchor, category: .shopping)
        let schedule = try #require(Bill.installmentSchedule(template: template, count: 3, seriesID: UUID(), calendar: calendar))
        #expect(schedule.map { $0.amount.minorUnits } == [3_334, 3_334, 3_333])
        #expect(schedule.map { calendar.component(.day, from: $0.dueDate) } == [31, 28, 31])
        #expect(schedule.map(\.occurrenceIndex) == [0, 1, 2])
        #expect(Bill.validInstallmentGroups(schedule))
        var duplicateDates = schedule
        duplicateDates[1].dueDate = duplicateDates[0].dueDate
        #expect(!Bill.validInstallmentGroups(duplicateDates))
        var shiftedAnchor = schedule
        shiftedAnchor[0].dueDate = shiftedAnchor[0].dueDate.addingTimeInterval(3600)
        #expect(!Bill.validInstallmentGroups(shiftedAnchor))
        #expect(CycleRoller.materialize(schedule, before: anchor.addingTimeInterval(400 * 86_400), calendar: calendar) == schedule)
        #expect(!Bill.validInstallmentGroups(Array(schedule.dropLast())))
        #expect(Bill.installmentSchedule(template: template, count: 121, seriesID: UUID(), calendar: calendar) == nil)
        let tooSmall = Bill(name: "Tiny", amount: gbp(2), dueDate: anchor)
        #expect(Bill.installmentSchedule(template: tooSmall, count: 3, seriesID: UUID(), calendar: calendar) == nil)
    }

    @Test func installmentsReserveBillsAndOnlySettlementPostsSpending() throws {
        let bank = card()
        let value = store(cards: [bank])
        let template = Bill(name: "Laptop", amount: gbp(30_001), dueDate: now, category: .shopping)
        let id = UUID()
        let generation = value.ledgerGeneration
        let balance = value.balance(of: bank)
        #expect(value.addInstallments(template, count: 3, seriesID: id, ledgerGeneration: generation))
        #expect(!value.addInstallments(template, count: 3, seriesID: id, ledgerGeneration: generation))
        #expect(!value.addInstallments(template, count: 3, seriesID: UUID(), ledgerGeneration: UUID()))
        #expect(value.bills.count == 3)
        #expect(value.payments.isEmpty)
        #expect(value.balance(of: bank) == balance)
        let first = try #require(value.bills.first)
        #expect(value.billsThisPeriod.map(\.id) == [first.id])
        #expect(value.billsTotalThisPeriod == 10_001)
        #expect(!value.replaceBillSeries(first, with: template))
        #expect(value.markPaid(first, from: bank.id))
        #expect(value.payments.count == 1)
        #expect(value.balance(of: bank) == gbp(89_999))
        #expect(value.payments.first?.billID == first.id)
        #expect(!value.markPaid(first, from: bank.id))
        value.undoLastChange()
        #expect(value.payments.isEmpty)
        #expect(value.balance(of: bank) == balance)
        #expect(value.bills.allSatisfy { !$0.isPaid })
        let decoded = try JSONDecoder().decode(MoneySnapshot.self, from: JSONEncoder().encode(value.snapshot))
        #expect(decoded.bills == value.bills)
        #expect(value.stopBillSeries(first))
        #expect(value.bills.isEmpty)
        #expect(value.payments.isEmpty)
    }
}


/// Small independent deterministic generator; no external property-testing dependency.
private struct FinancialCaseGenerator {
    var state: UInt64

    mutating func bounded(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 32) % UInt64(upperBound))
    }
}

@MainActor
struct SeededFinancialInvariantTests {
    @Test("Generated category allocations preserve the exact valued total")
    func categoryConservation() throws {
        let seed: UInt64 = 0x4B4F50504901
        var generator = FinancialCaseGenerator(state: seed)
        let categories: [SpendCategory] = [.groceries, .eatingOut, .shopping]
        for index in 0..<128 {
            let portions = categories.map { _ in generator.bounded(100_000) + 1 }
            let total = portions.reduce(0, +)
            let converted = index % 16 == 0 ? Int.max : generator.bounded(1_000_000)
            var payment = Payment(amount: Money(minorUnits: total, currencyCode: "KZT"),
                                  category: categories[0], cardID: UUID())
            payment.categoryAllocations = zip(categories, portions).map {
                CategoryAllocation(category: $0.0, minorUnits: $0.1)
            }
            let context = "seed=\(seed), case=\(index), portions=\(portions), valued=\(converted)"
            try #require(payment.hasValidCategoryAllocations, "\(context)")
            #expect(payment.categoryUnits(total: total) == payment.categoryAllocations, "\(context)")
            let result = payment.categoryUnits(total: converted)
            #expect(result.map(\.category) == categories, "\(context)")
            #expect(result.allSatisfy { $0.minorUnits >= 0 }, "\(context)")
            var sum = 0
            for part in result {
                let next = sum.addingReportingOverflow(part.minorUnits)
                try #require(!next.overflow, "\(context)")
                sum = next.partialValue
            }
            #expect(sum == converted, "\(context)")
            #expect(result == payment.categoryUnits(total: converted), "\(context)")
        }
    }

    @Test("Generated finite schedules preserve cents and original month-end anchor")
    func installmentConservation() throws {
        let seed: UInt64 = 0x4B4F50504902
        var generator = FinancialCaseGenerator(state: seed)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let currencies = ["JPY", "KZT", "KWD"]
        for index in 0..<96 {
            let year = 2020 + generator.bounded(16)
            let count = 2 + generator.bounded(119)
            let total = index % 16 == 0 ? Int.max : count + generator.bounded(1_000_000)
            let currency = currencies[index % currencies.count]
            let context = "seed=\(seed), case=\(index), year=\(year), count=\(count), amount=\(total), currency=\(currency)"
            let anchor = try #require(calendar.date(from: DateComponents(year: year, month: 1, day: 31)))
            let template = Bill(name: "Generated", amount: Money(minorUnits: total, currencyCode: currency), dueDate: anchor)
            let schedule = try #require(Bill.installmentSchedule(template: template, count: count, seriesID: UUID(), calendar: calendar), "\(context)")
            try #require(schedule.count == count, "\(context)")
            #expect(Bill.validInstallmentGroups(schedule), "\(context)")
            var sum = 0
            for (offset, bill) in schedule.enumerated() {
                let next = sum.addingReportingOverflow(bill.amount.minorUnits)
                try #require(!next.overflow, "\(context)")
                sum = next.partialValue
                let monthStart = try #require(calendar.date(from: DateComponents(year: year + offset / 12, month: 1 + offset % 12, day: 1)))
                let days = try #require(calendar.range(of: .day, in: .month, for: monthStart))
                let expected = try #require(calendar.date(byAdding: .day, value: days.count - 1, to: monthStart))
                #expect(bill.dueDate == expected, "\(context), offset=\(offset)")
                #expect(bill.occurrenceIndex == offset, "\(context)")
                #expect(bill.amount.currencyCode == currency, "\(context)")
                #expect(bill.amount.minorUnits == total / count + (offset < total % count ? 1 : 0), "\(context)")
            }
            #expect(sum == total, "\(context)")
        }
    }
}
