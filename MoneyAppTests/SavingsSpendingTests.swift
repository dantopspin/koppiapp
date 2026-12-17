import Foundation
import Testing
@testable import MoneyApp

struct SavingsSpendingTests {
    @Test func savingsSpendingIsLeftOutButCreditCardSpendingCounts() {
        let bank = Card(name: "Bank", currencyCode: "USD", tint: .violet, openingBalance: 0)
        let credit = Card(name: "Credit", currencyCode: "USD", tint: .ink, openingBalance: 0, isSpendable: false)
        let savings = Card(name: "Savings", currencyCode: "USD", tint: .mint, openingBalance: 0,
                           isSpendable: false, countsSpending: false)
        let cards = [bank, credit, savings]
        let payments = cards.map {
            Payment(kind: .moneyOut, amount: Money(minorUnits: 100, currencyCode: "USD"),
                    category: .fun, cardID: $0.id, note: "", date: .now)
        }
        #expect(payments.countedTowardDailyNumber(cards: cards).map(\.cardID) == [bank.id, credit.id])
    }
}
