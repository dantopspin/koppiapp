import Foundation
import Testing
@testable import MoneyApp

/// Changing the main currency re-values what is stored in it and leaves every
/// amount in the currency it was entered in.
@MainActor
struct MainCurrencyChangeTests {
    let calendar = Calendar(identifier: .gregorian)

    func makeStore(withRates: Bool = true) -> MoneyStore {
        let pounds = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 100_000)
        let start = calendar.startOfDay(for: .now)
        let end = calendar.date(byAdding: .day, value: 30, to: start) ?? start
        var plan = SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "GBP"), start: start, end: end)
        plan.categoryLimits = [.eatingOut: 20_000]
        let snapshot = MoneySnapshot(
            cards: [pounds],
            payments: [],
            bills: [],
            plan: plan,
            checkItems: [],
            defaultCardID: pounds.id
        )
        let store = MoneyStore(snapshot: snapshot, now: .now, calendar: calendar)
        // The test host may already hold cached rates from a real run: set them explicitly.
        store.rates = withRates
            ? RateTable(base: "GBP", rates: ["GBP": 1, "USD": 1.25, "JPY": 190], updatedAt: .now)
            : nil
        return store
    }

    @Test("The budget and category limits move to the new currency")
    func planIsConverted() throws {
        let store = makeStore()

        let budget = try #require(store.changeMainCurrency(to: "USD"))

        #expect(store.currencyCode == "USD")
        #expect(budget == store.plan.limit)
        #expect(store.plan.limit.minorUnits == 125_000)
        #expect(store.plan.categoryLimits[.eatingOut] == 25_000)
    }

    @Test("A payment keeps its own amount and currency")
    func paymentsKeepTheirCurrency() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        store.saveSpoken([SpokenPayment(note: "Lunch", minorUnits: 1_200, kind: .moneyOut, category: .eatingOut, repeats: nil)], cardID: card.id)

        store.changeMainCurrency(to: "USD")

        let saved = try #require(store.payments.first)
        #expect(saved.amount == Money(minorUnits: 1_200, currencyCode: "GBP"))
        #expect(saved.planAmount.currencyCode == "USD")
        #expect(saved.planAmount.minorUnits == 1_500)
        #expect(store.payments.allSatisfy { $0.hasValidHistoricalFX })
    }

    @Test("No rates means nothing changes")
    func noRatesNoChange() {
        let store = makeStore(withRates: false)

        #expect(store.mainCurrencyBlock(for: "USD") == .noRates)
        #expect(store.changeMainCurrency(to: "USD") == nil)
        #expect(store.currencyCode == "GBP")
        #expect(store.plan.limit.minorUnits == 100_000)
    }

    @Test("The same currency is not a change")
    func sameCurrency() {
        let store = makeStore()

        #expect(store.mainCurrencyBlock(for: "GBP") == .sameCurrency)
        #expect(store.changeMainCurrency(to: "GBP") == nil)
    }

    @Test("Whole-unit currencies round to their own minor units")
    func yenHasNoMinorUnits() throws {
        let store = makeStore()

        store.changeMainCurrency(to: "JPY")

        #expect(store.currencyCode == "JPY")
        #expect(store.plan.limit == Money(minorUnits: 190_000, currencyCode: "JPY"))
    }

    @Test("Switching there and back keeps every original amount")
    func roundTrip() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        store.saveSpoken([SpokenPayment(note: "Lunch", minorUnits: 1_200, kind: .moneyOut, category: .eatingOut, repeats: nil)], cardID: card.id)
        let before = store.payments.map(\.amount)

        store.changeMainCurrency(to: "USD")
        store.changeMainCurrency(to: "GBP")

        #expect(store.currencyCode == "GBP")
        #expect(store.payments.map(\.amount) == before)
        #expect(store.payments.allSatisfy { $0.planAmount.currencyCode == "GBP" })
    }

    @Test("The switched ledger reads back from disk format")
    func switchedLedgerDecodes() throws {
        let store = makeStore()
        let card = try #require(store.cards.first)
        store.saveSpoken([SpokenPayment(note: "Lunch", minorUnits: 1_200, kind: .moneyOut, category: .eatingOut, repeats: nil)], cardID: card.id)

        _ = store.changeMainCurrency(to: "USD")
        let data = try JSONEncoder().encode(store.snapshot)
        _ = try JSONDecoder().decode(MoneySnapshot.self, from: data)

        _ = store.changeMainCurrency(to: "JPY")
        let again = try JSONEncoder().encode(store.snapshot)
        _ = try JSONDecoder().decode(MoneySnapshot.self, from: again)
        #expect(store.currencyCode == "JPY")
    }
}
