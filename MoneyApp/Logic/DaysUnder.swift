import Foundation

/// Days in a row spent within the daily number.
///
/// A day counts when something was logged and it stayed within that day's number.
/// A day with nothing logged neither adds nor breaks: it can't be gamed upward by
/// not logging, and a quiet day isn't punished. A day over the number resets it.
/// Kept as a tiny on-device ledger of closed days, so it survives payday, when the
/// plan rolls and old days can no longer be recomputed.
enum DaysUnder {
    struct Ledger: Codable, Equatable {
        /// The last closed day looked at (start of day).
        var through: Date
        var count: Int
    }

    static let key = "daysUnderLedger"
    /// How far back a first run looks, inside the current plan.
    private static let bootstrapDays = 60

    static func load(defaults: UserDefaults = .standard) -> Ledger? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) }
    }

    static func save(_ ledger: Ledger, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(ledger) { defaults.set(data, forKey: key) }
    }

    /// Walks the closed days since the ledger last looked, up to yesterday.
    static func advance(
        _ ledger: Ledger?,
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        now: Date,
        calendar: Calendar,
        rates: RateTable? = nil
    ) -> Ledger? {
        let today = calendar.startOfDay(for: now)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return ledger }
        if let ledger, ledger.through >= yesterday { return ledger }

        var count = ledger?.count ?? 0
        var day: Date
        if let ledger, let next = calendar.date(byAdding: .day, value: 1, to: ledger.through) {
            day = next
        } else {
            let earliest = calendar.date(byAdding: .day, value: -bootstrapDays, to: today) ?? today
            day = max(calendar.startOfDay(for: plan.start), earliest)
        }
        while day <= yesterday {
            if plan.contains(day) {
                switch result(of: day, plan: plan, payments: payments, bills: bills, calendar: calendar, rates: rates) {
                case .under: count += 1
                case .over: count = 0
                case .quiet: break
                }
            } else if ledger != nil {
                // A day outside this plan that we never saw (the app wasn't opened
                // across payday): unknown, so don't claim it.
                count = 0
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return Ledger(through: yesterday, count: count)
    }

    enum Day { case under, over, quiet }

    static func result(
        of day: Date,
        plan: SpendingPlan,
        payments: [Payment],
        bills: [Bill],
        calendar: Calendar,
        rates: RateTable?
    ) -> Day {
        let logged = payments.contains { $0.isSpending && calendar.isDate($0.date, inSameDayAs: day) }
        guard logged else { return .quiet }
        let allowance = AllowanceCalculator.compute(plan: plan, payments: payments, bills: bills,
                                                    now: day, calendar: calendar, rates: rates)
        guard !allowance.isEstimate else { return .quiet }
        return allowance.spentToday <= allowance.dailyAmount ? .under : .over
    }

    /// What to show tonight: the closed days plus today, if today is logged and not over.
    static func streak(ledger: Ledger?, today: DailyAllowance?, todayLogged: Bool) -> Int {
        let closed = ledger?.count ?? 0
        guard let today else { return closed }
        if today.isOver { return 0 }
        return closed + (todayLogged && today.spentToday > 0 ? 1 : 0)
    }
}

extension MoneyStore {
    /// Days in a row within the daily number, for Today. Reads the saved ledger;
    /// `Reminders.advanceDaysUnder` keeps it current.
    var daysUnderStreak: Int {
        let logged = payments.contains { $0.isSpending && calendar.isDate($0.date, inSameDayAs: now) }
        return DaysUnder.streak(ledger: DaysUnder.load(), today: availableAllowance, todayLogged: logged)
    }
}
