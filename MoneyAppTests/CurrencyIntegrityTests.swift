import Foundation
import Testing
@testable import MoneyApp

struct CurrencyPrecisionRescaleTests {
    @Test("Legacy money rescaling preserves exact major units and refuses rounding")
    func exactRescaling() {
        #expect(CurrencyInfo.rescaleMinorUnits(150_000, from: 2, to: 0) == .exact(1_500))
        #expect(CurrencyInfo.rescaleMinorUnits(-150_000, from: 2, to: 0) == .exact(-1_500))
        #expect(CurrencyInfo.rescaleMinorUnits(150_001, from: 2, to: 0) == .nonRepresentable)
        #expect(CurrencyInfo.rescaleMinorUnits(-150_001, from: 2, to: 0) == .nonRepresentable)
        #expect(CurrencyInfo.rescaleMinorUnits(125, from: 2, to: 4) == .exact(12_500))
        #expect(CurrencyInfo.rescaleMinorUnits(12_500, from: 4, to: 2) == .exact(125))
        #expect(CurrencyInfo.rescaleMinorUnits(0, from: 0, to: 4) == .exact(0))
        #expect(CurrencyInfo.rescaleMinorUnits(Int.max, from: 2, to: 2) == .exact(Int.max))
        #expect(CurrencyInfo.rescaleMinorUnits(Int.min, from: 2, to: 2) == .exact(Int.min))
        #expect(CurrencyInfo.rescaleMinorUnits(Int.max, from: 2, to: 4) == .overflow)
        #expect(CurrencyInfo.rescaleMinorUnits(Int.min, from: 2, to: 4) == .overflow)
        #expect(CurrencyInfo.rescaleMinorUnits(Int.min, from: 2, to: 0) == .nonRepresentable)
        #expect(CurrencyInfo.rescaleMinorUnits(1, from: -1, to: 2) == .invalidPrecision)
        #expect(CurrencyInfo.rescaleMinorUnits(1, from: 2, to: 10) == .invalidPrecision)
    }
}

/// A payment belongs to the currency of the card it sits on. Stamping the plan's
/// currency on it corrupts that card's balance and misreads its decimals.
@MainActor
struct CurrencyIntegrityTests {
    let calendar = Calendar(identifier: .gregorian)

    func makeStore() -> MoneyStore {
        let pounds = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let yen = Card(name: "Japan", currencyCode: "JPY", tint: .ocean, openingBalance: 50_000)
        let start = calendar.startOfDay(for: .now)
        let end = calendar.date(byAdding: .day, value: 30, to: start) ?? start
        let snapshot = MoneySnapshot(
            cards: [pounds, yen],
            payments: [],
            bills: [],
            plan: SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "GBP"), start: start, end: end),
            checkItems: [],
            defaultCardID: pounds.id
        )
        let store = MoneyStore(snapshot: snapshot, now: .now, calendar: calendar)
        store.rates = RateTable(base: "GBP", rates: ["GBP": 1, "JPY": 190], updatedAt: .now)
        return store
    }

    @Test("An imported row lands in its card's currency, not the plan's")
    func importUsesTheCardCurrency() throws {
        let store = makeStore()
        let yen = try #require(store.cards.first { $0.currencyCode == "JPY" })
        let row = ImportedRow(date: .now, minorUnits: 1_500, isMoneyIn: false, note: "Ramen", category: .eatingOut)

        store.importPayments([row], into: yen.id)

        let saved = try #require(store.payments.first)
        #expect(saved.amount.currencyCode == "JPY")
        #expect(store.balance(of: yen).currencyCode == "JPY")
        #expect(store.balance(of: yen).minorUnits == 50_000 - 1_500)
    }

    @Test("Every payment matches the currency of the card it is on")
    func everyPaymentMatchesItsCard() throws {
        let store = makeStore()
        let yen = try #require(store.cards.first { $0.currencyCode == "JPY" })
        let pounds = try #require(store.cards.first { $0.currencyCode == "GBP" })

        store.importPayments([ImportedRow(date: .now, minorUnits: 900, isMoneyIn: false, note: "Coffee", category: .eatingOut)], into: yen.id)
        store.saveSpoken([SpokenPayment(note: "Lunch", minorUnits: 1_200, kind: .moneyOut, category: .eatingOut, repeats: nil)], cardID: pounds.id)

        for payment in store.payments {
            let card = try #require(store.card(id: payment.cardID))
            #expect(payment.amount.currencyCode == card.currencyCode, "\(payment.note) is in the wrong currency for \(card.name)")
        }
    }

    @Test("A rate of zero is a missing rate, not a conversion to nothing")
    func zeroRateIsMissing() {
        let table = RateTable(base: "GBP", rates: ["GBP": 1, "XXX": 0], updatedAt: .now)
        #expect(table.rate(from: "GBP", to: "XXX") == nil)
        #expect(table.convert(Money(minorUnits: 1_000, currencyCode: "GBP"), to: "XXX") == nil)
    }

    @Test("A payment waiting for a rate is marked waiting, not counted as zero")
    func pendingIsVisible() throws {
        let store = makeStore()
        store.rates = RateTable(base: "GBP", rates: ["GBP": 1, "JPY": 0], updatedAt: .now)
        let yen = try #require(store.cards.first { $0.currencyCode == "JPY" })

        store.save(Payment(amount: Money(minorUnits: 1_500, currencyCode: "JPY"), category: .eatingOut, cardID: yen.id, date: store.now))

        #expect(store.pendingConversionCount == 1, "A payment with no usable rate should be waiting, not silently zero")
    }

    @Test("Bills and caught payments go on a chosen card, never an arbitrary one")
    func noArbitraryCard() throws {
        let store = makeStore()
        let chosen = try #require(store.cards.last)
        store.defaultCardID = chosen.id

        store.catchPayment(amount: Money(minorUnits: 450, currencyCode: chosen.currencyCode), merchant: "Coffee Lab")

        #expect(store.checkItems.first?.suggestedCardID == chosen.id)
    }

    @Test("A card not lived on is never picked as the default")
    func defaultSkipsUnspendableCards() {
        let credit = Card(name: "Credit", currencyCode: "GBP", tint: .ink, openingBalance: 0, isSpendable: false)
        let cash = Card(name: "Cash", currencyCode: "GBP", tint: .lavender, openingBalance: 5_000)
        let start = calendar.startOfDay(for: .now)
        let snapshot = MoneySnapshot(
            cards: [credit, cash],
            payments: [],
            bills: [],
            plan: SpendingPlan(
                limit: Money(minorUnits: 5_000, currencyCode: "GBP"),
                start: start,
                end: calendar.date(byAdding: .day, value: 30, to: start) ?? start
            ),
            checkItems: []
        )
        let store = MoneyStore(snapshot: snapshot, now: .now, calendar: calendar)
        #expect(store.defaultCard?.id == cash.id)
    }

    @Test func editingPreservesHistoricalRate() throws {
        let store = makeStore()
        let card = try #require(store.cards.last)
        let payment = Payment(amount: Money(minorUnits: 1900, currencyCode: "JPY"), category: .groceries, cardID: card.id, date: store.now)
        #expect(store.save(payment))
        let old = try #require(store.payments.first)
        store.rates = RateTable(base: "GBP", rates: ["JPY": 200], updatedAt: .now)
        var edited = payment
        edited.note = "Edited note"
        #expect(store.save(edited))
        #expect(store.payments.first?.planAmount == old.planAmount)
        #expect(store.payments.first?.planRate == old.planRate)
    }

    @Test func invalidAccountCannotReceivePayment() throws {
        let store = makeStore()
        let card = try #require(store.cards.last)
        #expect(!store.save(Payment(amount: Money(minorUnits: 100, currencyCode: "GBP"), category: .groceries, cardID: card.id)))
        #expect(!store.save(Payment(amount: Money(minorUnits: 100, currencyCode: "GBP"), category: .groceries, cardID: UUID())))
        #expect(store.payments.isEmpty)
    }

    @Test func bulkConfirmationKeepsInvalidItemsForCorrection() throws {
        let store = makeStore()
        let card = try #require(store.cards.last)
        let valid = CheckItem(amount: Money(minorUnits: 1900, currencyCode: "JPY"), merchant: "Lunch", source: .applePay, suggestedCategory: .eatingOut, suggestedCardID: card.id, date: store.now)
        let invalid = CheckItem(amount: Money(minorUnits: 500, currencyCode: "GBP"), merchant: "Coffee", source: .applePay, suggestedCategory: .eatingOut, suggestedCardID: card.id, date: store.now)
        store.checkItems = [valid, invalid]
        store.confirmAll()
        #expect(store.checkItems.map(\.id) == [invalid.id])
        #expect(store.payments.map(\.id) == [valid.id])
        #expect(store.payments.first?.planAmount.minorUnits == 1000)
    }

    @Test("Money arithmetic saturates rather than trapping")
    func moneyDoesNotOverflow() {
        let huge = Money(minorUnits: .max, currencyCode: "GBP")
        let one = Money(minorUnits: 1, currencyCode: "GBP")
        #expect((huge + one).minorUnits == Int.max)
        #expect((Money(minorUnits: .min, currencyCode: "GBP") - one).minorUnits == Int.min)
        #expect([Int.max, 1, 1].clampedSum == Int.max)
    }
}

/// The top tile of Today's stack answers "how much money is on my cards".
/// Netting a credit card's debt into it made that total come out lower than a
/// single card beneath it, which is what the screenshots showed.
@MainActor
struct SpendableTotalTests {
    let calendar = Calendar(identifier: .gregorian)

    func store(cards: [Card], payments: [Payment] = []) -> MoneyStore {
        let start = calendar.startOfDay(for: .now)
        let snapshot = MoneySnapshot(
            cards: cards,
            payments: payments,
            bills: [],
            plan: SpendingPlan(
                limit: Money(minorUnits: 0, currencyCode: "GBP"),
                start: start,
                end: calendar.date(byAdding: .day, value: 30, to: start) ?? start
            ),
            checkItems: []
        )
        return MoneyStore(snapshot: snapshot, now: .now, calendar: calendar)
    }

    @Test("The total is never less than the largest single card")
    func totalNeverUndercutsACard() throws {
        let everyday = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 334_990)
        let credit = Card(name: "Credit card", currencyCode: "GBP", tint: .ink, openingBalance: -12_380)
        let cash = Card(name: "Cash", currencyCode: "GBP", tint: .lavender, openingBalance: 4_190)
        let store = store(cards: [everyday, credit, cash])

        let summaries = store.cardSummaries
        let total = try #require(summaries.first).balance.minorUnits
        let largest = summaries.dropFirst().map(\.balance.minorUnits).max() ?? 0

        #expect(total >= largest, "The total (\(total)) came out under a single card (\(largest))")
        #expect(total == 334_990 + 4_190)
    }

    @Test("A card in the red is not described as money you have")
    func debtIsLabelled() throws {
        let everyday = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let credit = Card(name: "Credit card", currencyCode: "GBP", tint: .ink, openingBalance: -5_000)
        let store = store(cards: [everyday, credit])

        let creditTile = try #require(store.cardSummaries.first { $0.name == "Credit card" })
        #expect(creditTile.caption != nil, "A negative balance kept the default 'Money you have'")
        #expect(try #require(store.cardSummaries.first { $0.name == "Everyday" }).caption == nil)
    }

    @Test("A card not lived on stays out of the total and says so")
    func trackedCardsExcluded() throws {
        let everyday = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let savings = Card(name: "Savings", currencyCode: "GBP", tint: .mint, openingBalance: 500_000, isSpendable: false)
        let store = store(cards: [everyday, savings])

        let summaries = store.cardSummaries
        #expect(try #require(summaries.first).balance.minorUnits == 100_000)
        #expect(try #require(summaries.first { $0.name == "Savings" }).caption != nil)
    }
}

@MainActor
struct AtomicTransferTests {
    @Test func balancesAndBudgetAreConserved() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date.now
        let start = calendar.startOfDay(for: now)
        let end = try #require(calendar.date(byAdding: .day, value: 30, to: start))
        let a = Card(name: "Cash", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let b = Card(name: "Savings", currencyCode: "GBP", tint: .mint, openingBalance: 0, isSpendable: false)
        let plan = SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "GBP"), start: start, end: end, rhythm: .monthly, cycleOpeningCash: 100_000)
        let store = MoneyStore(snapshot: MoneySnapshot(cards: [a,b], payments: [], bills: [], plan: plan, checkItems: []), now: now, calendar: calendar)
        let amount = Money(minorUnits: 20_000, currencyCode: "GBP")
        let transfer = Payment(kind: .move, amount: amount, category: .other, cardID: a.id, date: now, destinationCardID: b.id, destinationAmount: amount)
        #expect(store.save(transfer))
        #expect(store.balance(of: a).minorUnits == 80_000)
        #expect(store.balance(of: b).minorUnits == 20_000)
        #expect(store.plan.limit.minorUnits == 80_000)
        #expect(store.payments.filter(\.isSpending).isEmpty)
        #expect(CardFilter.card(b.id).includes(transfer))
        let decoded = try JSONDecoder().decode(Payment.self, from: JSONEncoder().encode(transfer))
        #expect(decoded == transfer)
        store.delete(transfer)
        #expect(store.balance(of: a).minorUnits == 100_000)
        #expect(store.balance(of: b).minorUnits == 0)
        store.undoLastChange()
        #expect(store.balance(of: b).minorUnits == 20_000)
        #expect(store.plan.limit.minorUnits == 80_000)
        let invalid = Payment(kind: .move, amount: amount, category: .other, cardID: a.id, date: now)
        #expect(!store.save(invalid))
        #expect(store.payments.count == 1)
    }
}

@MainActor
struct ForeignTransferTests {
    @Test func actualCreditAndFrozenValuation() throws {
        let store = CurrencyIntegrityTests().makeStore()
        let source = try #require(store.cards.first)
        let destination = try #require(store.cards.last)
        let sent = Money(minorUnits: 10000, currencyCode: "GBP")
        let received = Money(minorUnits: 18750, currencyCode: "JPY")
        let payment = Payment(kind: .move, amount: sent, category: .other, cardID: source.id, date: store.now, destinationCardID: destination.id, destinationAmount: received)
        #expect(store.save(payment))
        let saved = try #require(store.payments.first)
        #expect(store.balance(of: source).minorUnits == 90000)
        #expect(store.balance(of: destination).minorUnits == 68750)
        #expect(saved.destinationPlanAmount == sent)
        #expect(saved.destinationAmount == received)
        #expect(!saved.isSpending)
        store.rates = nil
        var edited = payment
        edited.note = "Changed note"
        #expect(store.save(edited))
        #expect(store.payments.first?.destinationPlanRate == saved.destinationPlanRate)
        #expect(store.payments.first?.destinationPlanAmount == saved.destinationPlanAmount)
        store.delete(payment)
        store.undoLastChange()
        #expect(store.balance(of: destination).minorUnits == 68750)
    }
    @Test func rejectsUnrepresentableAmounts() {
        #expect(Money.checked(major: Decimal(Int.max), currencyCode: "GBP") == nil)
        #expect(Money.checked(major: Decimal(1), currencyCode: "JPY")?.minorUnits == 1)
    }
}

@MainActor
struct FinalFinancialIntegrityTests {
    @Test func voiceRejectsUnvaluedForeignRecurringWithoutPartialSave() throws {
        let store = CurrencyIntegrityTests().makeStore()
        let yen = try #require(store.cards.first { $0.currencyCode == "JPY" })
        let items = [SpokenPayment(note: "Lunch", minorUnits: 1900, kind: .moneyOut, category: .eatingOut, repeats: nil),
                     SpokenPayment(note: "Rent", minorUnits: 10000, kind: .moneyOut, category: .bills, repeats: .monthly)]
        store.rates = nil
        #expect(!store.saveSpoken(items, cardID: yen.id))
        #expect(store.payments.isEmpty)
        #expect(store.bills.isEmpty)
        store.rates = RateTable(base: "GBP", rates: ["JPY": 190], updatedAt: .now)
        #expect(store.saveSpoken([items[0]], cardID: yen.id))
        #expect(store.payments.first?.planAmount.minorUnits == 1000)
    }

    @Test func linkedPaymentCannotChangeAmountOrKind() throws {
        let store = CurrencyIntegrityTests().makeStore()
        let bill = Bill(name: "Rent", amount: Money(minorUnits: 1000, currencyCode: "GBP"), dueDate: store.now)
        store.addBill(bill)
        #expect(store.markPaid(bill))
        let original = try #require(store.payments.first)
        var changed = original
        changed.amount.minorUnits = 2000
        #expect(!store.save(changed))
        changed = original
        changed.kind = .moneyIn
        #expect(!store.save(changed))
        changed = original
        changed.note = "Rent paid"
        #expect(store.save(changed))
        #expect(store.bills.first(where: { $0.id == bill.id })?.paidOn == changed.date)
        store.delete(changed)
        #expect(store.bills.first(where: { $0.id == bill.id })?.paidOn == nil)
        store.undoLastChange()
        #expect(store.bills.first(where: { $0.id == bill.id })?.paidOn == changed.date)
    }

    @Test func overflowingConversionIsNotAccepted() {
        let rate = RateTable(base: "GBP", rates: ["USD": 100], updatedAt: .now)
        #expect(rate.convert(Money(minorUnits: Int.max, currencyCode: "GBP"), to: "USD") == nil)
    }
}

@MainActor
struct ForeignBillValuationTests {
    @Test func foreignObligationUsesPlanUnitsAndActualAccountCurrency() throws {
        let store = CurrencyIntegrityTests().makeStore()
        let yen = try #require(store.cards.first { $0.currencyCode == "JPY" })
        let bill = Bill(name: "Subscription", amount: Money(minorUnits: 1900, currencyCode: "JPY"), dueDate: store.now)
        #expect(store.addBill(bill))
        let saved = try #require(store.bills.first { $0.id == bill.id })
        #expect(saved.planValuation?.minorUnits == 1000)
        #expect(store.billsTotalThisPeriod == 1000)
        #expect(store.markPaid(saved))
        #expect(store.balance(of: yen).minorUnits == 48100)
        #expect(store.payments.first?.planAmount.minorUnits == 1000)
    }
}
