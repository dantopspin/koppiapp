#if DEBUG
import Foundation

/// The numbers on the approved mockup, so the build can be compared with it.
/// Held in memory only: nothing is read from or written to disk.
extension MoneyStore {
    /// The demo numbers, saved like a real ledger the first time, then read back on
    /// every launch. For testing what survives a restart (a currency switch, say).
    static func persistentDemo(now: Date = .now, calendar: Calendar = .current) -> MoneyStore {
        guard case .empty = MoneySnapshot.load() else { return launch(now: now, calendar: calendar) }
        let store = MoneyStore(snapshot: designDemo(now: now, calendar: calendar).snapshot,
                               now: now, calendar: calendar, writer: .shared)
        store.persist()
        return store
    }

    static func designDemo(now: Date = .now, calendar: Calendar = .current) -> MoneyStore {
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, hour: Int) -> Date {
            let date = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            return calendar.date(byAdding: .hour, value: hour, to: date) ?? date
        }
        func usd(_ cents: Int) -> Money { Money(minorUnits: cents, currencyCode: "USD") }

        // Opening balances include what the demo payments below take out again.
        let travel = Card(name: "Travel", currencyCode: "USD", tint: .bone, openingBalance: 42_000, isSpendable: false, countsSpending: false)
        let joint = Card(name: "Joint", currencyCode: "USD", tint: .ink, lastFour: "0937", openingBalance: 91_050, isSpendable: false, countsSpending: false)
        let savings = Card(name: "Savings", currencyCode: "USD", tint: .mint, openingBalance: 300_000, isSpendable: false, countsSpending: false)
        let cash = Card(name: "Cash", currencyCode: "USD", tint: .sun, openingBalance: 10_120)
        let main = Card(name: "Main bank", currencyCode: "USD", tint: .ocean, lastFour: "4821", openingBalance: -49_490)

        func spend(_ cents: Int, _ note: String, _ category: SpendCategory, _ card: Card, _ offset: Int, _ hour: Int) -> Payment {
            Payment(amount: usd(cents), category: category, cardID: card.id, note: note, date: day(offset, hour: hour))
        }
        var payments = [
            spend(700, "Lunch", .eatingOut, cash, 0, 13),
            spend(250, "Metro", .transport, main, 0, 10),
            spend(450, "Coffee", .eatingOut, main, 0, 9),
            spend(3_240, "Groceries", .groceries, main, -1, 18),
            spend(320, "Bakery", .groceries, cash, -1, 9),
            spend(600, "Taxi", .transport, cash, -3, 22),
        ]
        // Older habits, so quick log has a ranking.
        payments += (25...27).map { spend(450, "Coffee", .eatingOut, main, -$0, 9) }
        payments += (25...26).map { spend(250, "Metro", .transport, main, -$0, 10) }
        payments.append(spend(700, "Lunch", .eatingOut, main, -28, 13))
        // Pay and a transfer at the start of the month.
        let monthStart = calendar.dateInterval(of: .month, for: today)?.start ?? today
        let firstOfMonth = calendar.date(byAdding: .hour, value: 8, to: monthStart) ?? monthStart
        payments.append(Payment(kind: .moneyIn, amount: usd(240_000), category: .income, cardID: main.id,
                                note: "Salary", date: firstOfMonth))
        payments.append(Payment(kind: .move, amount: usd(20_000), category: .other, cardID: main.id,
                                note: "To Savings", date: firstOfMonth,
                                destinationCardID: savings.id, destinationAmount: usd(20_000)))

        // $62 a day for 16 days, after the five bills.
        let plan = SpendingPlan(limit: usd(110_000), start: today, end: day(16, hour: 0),
                                categoryLimits: [.eatingOut: 20_000, .transport: 8_000, .shopping: 15_000],
                                activation: .active)
        func bill(_ name: String, _ cents: Int, _ offset: Int, _ symbol: String, subscription: Bool = false) -> Bill {
            Bill(name: name, amount: usd(cents), dueDate: day(offset, hour: 9), systemImage: symbol,
                 isSubscription: subscription ? true : nil)
        }
        let bills = [
            bill("Phone", 3_500, 1, "iphone"),
            bill("Gym", 4_000, 3, "dumbbell"),
            bill("Internet", 2_500, 6, "wifi"),
            bill("Music", 500, 8, "music.note"),
            bill("Storage", 300, 10, "externaldrive"),
            bill("Video", 1_200, 20, "play.rectangle", subscription: true),
            bill("News", 600, 24, "newspaper", subscription: true),
            bill("Apps", 300, 27, "square.grid.2x2", subscription: true),
        ]
        let checks = [
            CheckItem(amount: usd(620), merchant: "Blue Bottle", source: .applePay, suggestedCategory: .eatingOut, suggestedCardID: main.id, date: day(0, hour: 9)),
            CheckItem(amount: usd(480), merchant: "Yandex Go", source: .bankAlert, suggestedCategory: .transport, suggestedCardID: main.id, date: day(0, hour: 8)),
            CheckItem(amount: usd(350), merchant: "Bakery", source: .voice, suggestedCategory: .groceries, suggestedCardID: main.id, date: day(0, hour: 8)),
            CheckItem(amount: usd(1_840), merchant: "Green Market", source: .photo, suggestedCategory: .groceries, suggestedCardID: main.id, date: day(-1, hour: 19), isMaybeDuplicate: true),
            CheckItem(amount: usd(1_240), merchant: "Uber", source: .applePay, suggestedCategory: .transport, suggestedCardID: main.id, date: day(-1, hour: 23), needsCardSelection: true),
        ]
        var snapshot = MoneySnapshot(
            cards: [travel, joint, savings, cash, main], payments: payments, bills: bills, plan: plan,
            checkItems: checks,
            debts: [Debt(person: "Alex", amount: usd(153_050), direction: .iOwe)],
            savingsGoals: [SavingsGoal(cardID: savings.id, name: "Emergency fund", target: usd(500_000)),
                           SavingsGoal(cardID: travel.id, name: "Lisbon", target: usd(120_000))],
            recurringIncomes: [RecurringIncome(name: "Salary", amount: usd(240_000), cardID: main.id,
                                               nextExpectedDate: day(16, hour: 9))])
        snapshot.defaultCardID = main.id
        // A week of totals, so Net worth has a line to draw.
        snapshot.netWorthHistory = [350_000, 362_000, 358_000, 371_000, 380_000, 392_000].enumerated().compactMap {
            NetWorthObservation.capture(
                worth: NetWorth(cards: $0.element, things: 0, owedToYou: 0, youOwe: 0, skippedOtherCurrency: 0),
                currencyCode: "USD", at: day($0.offset - 6, hour: 12), calendar: calendar,
                usesCurrencyConversion: false)
        }
        return MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
    }
}
#endif
