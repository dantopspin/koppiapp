#if DEBUG
import Foundation

/// The numbers on the approved mockup, so the build can be compared with it.
/// Held in memory only: nothing is read from or written to disk.
extension MoneyStore {
    static func designDemo(now: Date = .now, calendar: Calendar = .current) -> MoneyStore {
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, hour: Int) -> Date {
            let date = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            return calendar.date(byAdding: .hour, value: hour, to: date) ?? date
        }
        func usd(_ cents: Int) -> Money { Money(minorUnits: cents, currencyCode: "USD") }

        // Opening balances include what the demo payments below take out again.
        let travel = Card(name: "Travel", currencyCode: "USD", tint: .bone, openingBalance: 42_000, isSpendable: false)
        let joint = Card(name: "Joint", currencyCode: "USD", tint: .ink, lastFour: "0937", openingBalance: 91_050, isSpendable: false)
        let savings = Card(name: "Savings", currencyCode: "USD", tint: .mint, openingBalance: 320_000, isSpendable: false)
        let cash = Card(name: "Cash", currencyCode: "USD", tint: .sun, openingBalance: 9_200)
        let main = Card(name: "Main bank", currencyCode: "USD", tint: .ocean, lastFour: "4821", openingBalance: 167_270)

        func spend(_ cents: Int, _ note: String, _ category: SpendCategory, _ card: Card, _ offset: Int, _ hour: Int) -> Payment {
            Payment(amount: usd(cents), category: category, cardID: card.id, note: note, date: day(offset, hour: hour))
        }
        var payments = [
            spend(700, "Lunch", .eatingOut, cash, 0, 13),
            spend(250, "Metro", .transport, main, 0, 10),
            spend(450, "Coffee", .eatingOut, main, 0, 9),
        ]
        // Earlier habits, before this pay cycle, so quick log has a ranking.
        payments += (1...3).map { spend(450, "Coffee", .eatingOut, main, -$0, 9) }
        payments += (1...2).map { spend(250, "Metro", .transport, main, -$0, 10) }
        payments.append(spend(700, "Lunch", .eatingOut, main, -1, 13))

        // $62 a day for 16 days, after the two bills.
        let plan = SpendingPlan(limit: usd(106_700), start: today, end: day(16, hour: 0), activation: .active)
        let bills = [
            Bill(name: "Phone", amount: usd(3_500), dueDate: day(1, hour: 9), systemImage: "iphone"),
            Bill(name: "Gym", amount: usd(4_000), dueDate: day(3, hour: 9), systemImage: "dumbbell"),
        ]
        let checks = [
            CheckItem(amount: usd(450), merchant: "Coffee Lab", source: .applePay, suggestedCategory: .eatingOut, suggestedCardID: main.id, date: day(0, hour: 9)),
            CheckItem(amount: usd(1_899), merchant: "Bookshop", source: .bankAlert, suggestedCategory: .shopping, suggestedCardID: main.id, date: day(-1, hour: 18)),
        ]
        var snapshot = MoneySnapshot(cards: [travel, joint, savings, cash, main], payments: payments,
                                     bills: bills, plan: plan, checkItems: checks)
        snapshot.defaultCardID = main.id
        return MoneyStore(snapshot: snapshot, now: now, calendar: calendar)
    }
}
#endif
