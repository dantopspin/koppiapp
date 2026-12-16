import Foundation
import Testing
@testable import MoneyApp

/// The spec's binding money rules. If any of these fail, the app shows a wrong number.
@MainActor
struct AllowanceCalculatorTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London") ?? .gmt
        return calendar
    }()

    var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 10)) ?? .now
    }

    func day(_ offset: Int, hour: Int = 12) -> Date {
        let start = calendar.startOfDay(for: now)
        let date = calendar.date(byAdding: .day, value: offset, to: start) ?? start
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: date) ?? date
    }

    func gbp(_ pence: Int) -> Money { Money(minorUnits: pence, currencyCode: "GBP") }

    var plan: SpendingPlan {
        SpendingPlan(limit: gbp(200_000), start: day(-17, hour: 0), end: day(13, hour: 0))
    }

    var bills: [Bill] {
        [
            Bill(name: "Rent", amount: gbp(55_000), dueDate: day(2)),
            Bill(name: "Phone", amount: gbp(2_400), dueDate: day(5)),
            Bill(name: "Gym", amount: gbp(2_600), dueDate: day(9)),
        ]
    }

    let card = UUID()

    var spentBefore: [Payment] {
        [Payment(amount: gbp(70_000), category: .groceries, cardID: card, date: day(-3))]
    }

    @Test("Worked example: (2,000 − 700 − 600) ÷ 13 = £53.85")
    func workedExample() {
        let result = AllowanceCalculator.compute(plan: plan, payments: spentBefore, bills: bills, now: now, calendar: calendar)
        #expect(result.daysLeft == 13)
        #expect(result.dailyAmount == 5_385)
        #expect(result.remainingToday == 5_385)
    }

    @Test("After a £12 lunch the ring shows £41.85")
    func afterLunch() {
        let lunch = Payment(amount: gbp(1_200), category: .eatingOut, cardID: card, date: day(0))
        let result = AllowanceCalculator.compute(plan: plan, payments: spentBefore + [lunch], bills: bills, now: now, calendar: calendar)
        #expect(result.dailyAmount == 5_385)
        #expect(result.remainingToday == 4_185)
        #expect(!result.isOver)
    }

    @Test("Paying a bill due today doesn't lower today's number")
    func billDueTodayPaidToday() {
        var dueToday = Bill(name: "Phone", amount: gbp(2_400), dueDate: day(0, hour: 9))
        let before = AllowanceCalculator.compute(plan: plan, payments: spentBefore, bills: [dueToday], now: now, calendar: calendar)

        dueToday.paidOn = day(0, hour: 11)
        let payment = Payment(amount: gbp(2_400), category: .bills, cardID: card, date: day(0, hour: 11), billID: dueToday.id)
        let after = AllowanceCalculator.compute(plan: plan, payments: spentBefore + [payment], bills: [dueToday], now: now, calendar: calendar)

        #expect(after.dailyAmount == before.dailyAmount)
        #expect(after.remainingToday == before.remainingToday)
    }

    @Test("A bill paid before today leaves B_unpaid and is counted in S_before")
    func billPaidEarlier() {
        var rent = bills[0]
        rent.paidOn = day(-1)
        let rentPayment = Payment(amount: gbp(55_000), category: .bills, cardID: card, date: day(-1), billID: rent.id)
        let result = AllowanceCalculator.compute(
            plan: plan,
            payments: spentBefore + [rentPayment],
            bills: [rent, bills[1], bills[2]],
            now: now,
            calendar: calendar
        )
        #expect(result.dailyAmount == 5_385)
    }

    @Test("Money in and moves are never spending")
    func incomeAndMovesIgnored() {
        let pay = Payment(kind: .moneyIn, amount: gbp(300_000), category: .income, cardID: card, date: day(-2))
        let move = Payment(kind: .move, amount: gbp(10_000), category: .other, cardID: card, date: day(-1))
        let result = AllowanceCalculator.compute(plan: plan, payments: spentBefore + [pay, move], bills: bills, now: now, calendar: calendar)
        #expect(result.dailyAmount == 5_385)
    }

    @Test("Going over shows how much and tomorrow's new number")
    func overToday() {
        let dinner = Payment(amount: gbp(9_385), category: .eatingOut, cardID: card, date: day(0))
        let result = AllowanceCalculator.compute(plan: plan, payments: spentBefore + [dinner], bills: bills, now: now, calendar: calendar)
        #expect(result.isOver)
        #expect(result.remainingToday == -4_000)
        // (2,000 − 700 − 93.85 − 600) ÷ 12 = 50.51
        #expect(result.tomorrowAmount == 5_051)
    }

    @Test("Rounds half away from zero", arguments: [
        (70_000, 13, 5_385),
        (10, 4, 3),
        (-10, 4, -3),
        (9, 4, 2),
        (0, 7, 0),
    ])
    func rounding(numerator: Int, denominator: Int, expected: Int) {
        #expect(AllowanceCalculator.divideRounded(numerator, by: denominator) == expected)
    }

    @Test("Last day of the period still divides by 1")
    func lastDay() {
        let shortPlan = SpendingPlan(limit: gbp(10_000), start: day(-5, hour: 0), end: day(1, hour: 0))
        let result = AllowanceCalculator.compute(plan: shortPlan, payments: [], bills: [], now: now, calendar: calendar)
        #expect(result.daysLeft == 1)
        #expect(result.dailyAmount == 10_000)
    }
}


extension AllowanceCalculatorTests {
    @Test("Combined allowance and pool preserve the legacy pool result across ledger states")
    func combinedAllowancePoolParity() {
        let worked = AllowanceCalculator.computeWithPool(plan: plan, payments: spentBefore,
            bills: bills, now: now, calendar: calendar)
        #expect(worked.remainingPool == 70_000)
        #expect(worked.allowance.dailyAmount == 5_385)
        let foreign = Payment(amount: Money(minorUnits: 1000, currencyCode: "EUR"),
                              category: .groceries, cardID: card, date: day(-1))
        let large = Payment(amount: gbp(Int.max), category: .groceries, cardID: card, date: day(-1))
        let future = Payment(amount: gbp(1000), category: .groceries, cardID: card, date: day(4))
        var paid = bills[0]
        paid.paidOn = day(0)
        let linked = Payment(amount: paid.amount, category: .bills, cardID: card, date: day(0), billID: paid.id)
        for ledger in [spentBefore, spentBefore + [foreign], spentBefore + [large],
                       spentBefore + [future], spentBefore + [linked]] {
            for obligations in [bills, [paid, bills[1], bills[2]], []] {
                for instant in [now, day(1), day(12)] {
                    let combined = AllowanceCalculator.computeWithPool(plan: plan, payments: ledger,
                        bills: obligations, now: instant, calendar: calendar)
                    #expect(combined.remainingPool == AllowanceCalculator.remainingPool(plan: plan,
                        payments: ledger, bills: obligations, now: instant, calendar: calendar))
                    #expect(combined.allowance == AllowanceCalculator.compute(plan: plan,
                        payments: ledger, bills: obligations, now: instant, calendar: calendar))
                }
            }
        }
    }
}
