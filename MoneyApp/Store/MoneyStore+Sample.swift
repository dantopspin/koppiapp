import Foundation

extension MoneyStore {
    /// A production first launch must never treat illustrative records as real.
    static func initialEmptyLedger(now: Date, calendar: Calendar, debugSample: Bool = false) -> MoneySnapshot {
        if debugSample { return sampleSnapshot(now: now, calendar: calendar) }
        return .empty(currencyCode: Locale.current.currency?.identifier ?? "USD", now: now, calendar: calendar)
    }

    /// The spec's worked example as live data: plan £2,000, £700 spent before today,
    /// rent £550 + phone £24 + gym £26 unpaid, 13 days left, a £12 lunch today.
    /// Today shows A = £53.85 and the ring £41.85.
    static func sample(now: Date = .now, calendar: Calendar = .current) -> MoneyStore {
        MoneyStore(snapshot: sampleSnapshot(now: now, calendar: calendar), now: now, calendar: calendar)
    }

    static func sampleSnapshot(now: Date, calendar: Calendar) -> MoneySnapshot {
        let code = "GBP"
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, hour: Int = 12) -> Date {
            let date = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            return calendar.date(bySettingHour: hour, minute: 10, second: 0, of: date) ?? date
        }
        func gbp(_ pence: Int) -> Money { Money(minorUnits: pence, currencyCode: code) }

        let main = Card(name: "Everyday", currencyCode: code, tint: .violet, lastFour: "4821", openingBalance: 182_000)
        let credit = Card(name: "Credit card", currencyCode: code, tint: .ink, lastFour: "1007", openingBalance: 0, isSpendable: false)
        let cash = Card(name: "Cash", currencyCode: code, tint: .lavender, openingBalance: 6_000)

        let periodEnd = calendar.date(byAdding: .day, value: 13, to: today) ?? today
        let periodStart = calendar.date(byAdding: .day, value: -17, to: today) ?? today
        let plan = SpendingPlan(
            limit: gbp(200_000),
            start: periodStart,
            end: periodEnd,
            categoryLimits: [.groceries: 30_000, .eatingOut: 15_000, .fun: 10_000]
        )

        let history: [(Int, Int, SpendCategory, String, Card)] = [
            (-16, 6_420, .groceries, "Big shop", main),
            (-15, 1_150, .eatingOut, "Pizza", credit),
            (-14, 2_400, .transport, "Train", main),
            (-12, 3_890, .shopping, "Shoes", credit),
            (-11, 1_299, .fun, "Cinema", main),
            (-10, 5_210, .groceries, "Food shop", main),
            (-9, 820, .eatingOut, "Coffee and cake", cash),
            (-8, 1_760, .transport, "Taxi", main),
            (-7, 4_480, .groceries, "Food shop", main),
            (-6, 2_150, .health, "Pharmacy", main),
            (-5, 1_340, .eatingOut, "Lunch", credit),
            (-4, 6_000, .fun, "Concert", credit),
            (-3, 3_970, .groceries, "Food shop", main),
            (-2, 990, .eatingOut, "Coffee", cash),
            (-1, 2_480, .transport, "Petrol", main),
        ]
        var payments = history.map { item in
            Payment(amount: gbp(item.1), category: item.2, cardID: item.4.id, note: item.3, date: day(item.0, hour: 13))
        }
        // Top up to exactly £700 spent before today, as in the worked example.
        let balancing = 70_000 - payments.sum
        payments.append(Payment(amount: gbp(balancing), category: .home, cardID: main.id, note: "Home bits", date: day(-13, hour: 17)))
        payments.append(Payment(kind: .moneyIn, amount: gbp(210_000), category: .income, cardID: main.id, note: "Pay", date: day(-17, hour: 9)))
        payments.append(Payment(amount: gbp(1_200), category: .eatingOut, cardID: main.id, note: "Lunch", date: day(0, hour: 12)))

        let bills = [
            Bill(name: "Rent", amount: gbp(55_000), dueDate: day(2, hour: 9), systemImage: "house"),
            Bill(name: "Phone", amount: gbp(2_400), dueDate: day(5, hour: 9), systemImage: "iphone"),
            Bill(name: "Gym", amount: gbp(2_600), dueDate: day(9, hour: 9), systemImage: "figure.run"),
        ]

        let checkItems = [
            CheckItem(amount: gbp(450), merchant: "Coffee Lab", source: .applePay, suggestedCategory: .eatingOut, suggestedCardID: main.id, date: day(0, hour: 9)),
            CheckItem(amount: gbp(1_899), merchant: "Bookshop", source: .bankAlert, suggestedCategory: .shopping, suggestedCardID: credit.id, date: day(-1, hour: 18)),
            CheckItem(amount: gbp(1_899), merchant: "Bookshop", source: .bankAlert, suggestedCategory: .shopping, suggestedCardID: credit.id, date: day(-1, hour: 18), isMaybeDuplicate: true),
        ]

        let debts = [
            Debt(person: "Aisha", amount: gbp(4_000), direction: .owedToMe, dueDate: day(6), note: "Concert ticket", createdOn: day(-4)),
            Debt(person: "Tom", amount: gbp(2_500), direction: .iOwe, note: "Dinner", createdOn: day(-2)),
        ]
        let things = [OwnedThing(name: "Savings pot", value: gbp(250_000), updatedOn: day(-10))]

        return MoneySnapshot(cards: [main, credit, cash], payments: payments, bills: bills, plan: plan, checkItems: checkItems, debts: debts, things: things)
    }
}
