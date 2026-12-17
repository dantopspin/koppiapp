import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct WalletAmountTests {
    private func parse(_ text: String, card: String = "USD", region: String = "US",
                       explicit: String? = nil, localeID: String = "en_US") -> Money? {
        let regions = ["US": "USD", "CA": "CAD", "KZ": "KZT", "CN": "CNY"]
        return WalletAmount.parse(text, explicitCurrency: explicit, cardCurrency: card,
                                  regionCurrency: regions[region], locale: Locale(identifier: localeID))
    }

    @Test func readsWalletFormats() {
        #expect(parse("$12.34") == Money(minorUnits: 1234, currencyCode: "USD"))
        #expect(parse("CA$12.34") == Money(minorUnits: 1234, currencyCode: "CAD"))
        #expect(parse("$12.34", region: "CA") == Money(minorUnits: 1234, currencyCode: "CAD"))
        #expect(parse("12,34 €") == Money(minorUnits: 1234, currencyCode: "EUR"))
        #expect(parse("1\u{00A0}500 ₸", region: "KZ") == Money(minorUnits: 150_000, currencyCode: "KZT"))
        #expect(parse("$1,234") == Money(minorUnits: 123_400, currencyCode: "USD"))
        #expect(parse("1.234,50 EUR") == Money(minorUnits: 123_450, currencyCode: "EUR"))
        #expect(parse("¥1,200", card: "JPY") == Money(minorUnits: 1200, currencyCode: "JPY"))
        #expect(parse("₹1,23,456.00") == Money(minorUnits: 12_345_600, currencyCode: "INR"))
        #expect(parse("12.5", card: "EUR") == Money(minorUnits: 1250, currencyCode: "EUR"))
    }

    @Test func refusesToGuess() {
        for text in ["", "abc", "-$5.00", "($5.00)", "Rp 12.000", "¥100", "$0.00", "$1,2,3"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    private func makeStore() -> MoneyStore {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let main = Card(name: "Main", currencyCode: "USD", tint: .violet, openingBalance: 200_000, isSpendable: true)
        let travel = Card(name: "Travel", currencyCode: "USD", tint: .mint, openingBalance: 100_000, isSpendable: true)
        let plan = SpendingPlan(limit: Money(minorUnits: 150_000, currencyCode: "USD"), start: now,
                                end: calendar.date(byAdding: .day, value: 14, to: now)!, cycleOpeningCash: 300_000)
        let snapshot = MoneySnapshot(cards: [main, travel], payments: [], bills: [], plan: plan, checkItems: [])
        return MoneyStore(snapshot: snapshot, now: now, calendar: calendar,
                          writer: SnapshotWriter(save: { _ in }, remove: {}))
    }

    private func capture(_ store: MoneyStore, amount: String?, card: String?) async throws {
        _ = try await CatchApplePayIntent.captureWallet(
            amountText: amount, merchant: nil, currencyCode: nil, cardName: card, cardLastFour: nil,
            store: store, defaults: UserDefaults(suiteName: "WalletAmountTests")!,
            locale: Locale(identifier: "en_US"), hasFinishedOnboarding: { true }, isPro: { true },
            confirmPrompt: { _, _, _ in .cancelled }
        )
    }

    @Test func routesByWalletCardName() async throws {
        let store = makeStore()
        try await capture(store, amount: "$4.50", card: "travel")
        #expect(store.checkItems.first?.suggestedCardID == store.activeCards.first { $0.name == "Travel" }?.id)
        #expect(store.checkItems.first?.needsCardSelection != true)
    }

    @Test func unknownCardNameAsksForTheCard() async throws {
        let store = makeStore()
        try await capture(store, amount: "$4.50", card: "Some Bank Visa")
        #expect(store.checkItems.first?.needsCardSelection == true)
    }

    @Test func emptyAmountThrowsAndAddsNothing() async {
        let store = makeStore()
        await #expect(throws: (any Error).self) { try await capture(store, amount: nil, card: nil) }
        #expect(store.checkItems.isEmpty)
    }
}
