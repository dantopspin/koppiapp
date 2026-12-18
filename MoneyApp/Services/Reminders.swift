import Foundation
@preconcurrency import UserNotifications

/// The local reminders onboarding promises: the evening before a bill is due,
/// and the morning number.
///
/// Bills and the morning number are rebuilt from scratch whenever the data
/// changes or the app opens, so they never go stale. Only the next morning is
/// scheduled: its number is only true if nothing else changes, and a week of
/// stale mornings would be worse than none.
@MainActor
enum Reminders {
    /// Settings toggles. Both on by default once permission is granted.
    static let billsKey = "remindBills"
    static let morningKey = "remindMorning"
    static let eveningKey = "remindEvening"
    static let limitsKey = "remindCategoryLimits"
    private static let limitPrefix = "category-limit."
    private static let limitLedgerKey = "categoryLimitAlertLedger"

    private static let billPrefix = "bill."
    private static let morningID = "morning"
    private static let eveningID = "evening"
    private static let trialID = "trial"
    private static let morningHour = 8
    private static let eveningHour = 21
    private static let billEveningHour = 18
    /// iOS keeps at most 64 pending requests per app.
    private static let maxBills = 20

    private static var center: UNUserNotificationCenter { .current() }

    /// `providesAppNotificationSettings` adds a "Money Notification Settings"
    /// link in the system's Settings that opens our own Reminders section.
    static func requestPermission() async -> Bool {
        let granted = (try? await center.requestAuthorization(options: [.alert, .badge, .sound, .providesAppNotificationSettings])) ?? false
        return granted
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    static func isAllowed() async -> Bool {
        await notifications.isAllowed()
    }

    /// Where bill and morning reminders go. Tests put their own here.
    static var notifications: any ReminderCenter = SystemReminderCenter()

    /// Bill and morning reminders carry amounts; the trial one is about the
    /// subscription, which deleting your records doesn't end.
    static func isFinancial(_ identifier: String) -> Bool {
        identifier.hasPrefix(billPrefix) || identifier == morningID || identifier == eveningID || identifier.hasPrefix(limitPrefix)
    }

    private static let rescheduling = LatestOnly()

    /// Safe to call on every change: one rebuild runs at a time, and calls during it
    /// become one more, so an older one can't finish last and leave stale reminders.
    static func reschedule(for store: MoneyStore) async {
        await rescheduling.run { isCurrent in
            await rebuild(for: store, isCurrent: isCurrent)
        }
    }

    private static func rebuild(for store: MoneyStore, isCurrent: () -> Bool) async {
        let stale = await notifications.pendingIdentifiers().filter { isFinancial($0) && !$0.hasPrefix(limitPrefix) }
        notifications.removePending(stale)
        // No card means no plan yet: a first run, or onboarding again after "Delete
        // all data". There's no number or bill to remind anyone about, and none shown
        // may still carry old amounts: this runs after any rebuild that was already
        // going, so it also catches one that fired while that rebuild finished.
        guard hasPlan(store), !store.isWriteBlocked else {
            notifications.removeDelivered(await notifications.deliveredIdentifiers().filter(isFinancial))
            notifications.removePending(await notifications.pendingIdentifiers().filter { $0.hasPrefix(limitPrefix) })
            if !hasPlan(store) {
                UserDefaults.standard.removeObject(forKey: limitLedgerKey)
                UserDefaults.standard.removeObject(forKey: DaysUnder.key)
            }
            return
        }
        advanceDaysUnder(for: store)
        guard await notifications.isAllowed() else { return }

        for request in buildRequests(for: store) {
            // A newer rebuild is waiting and starts by clearing these.
            guard isCurrent() else { return }
            try? await notifications.add(request)
        }
        guard isCurrent() else { return }
        await rebuildLimitAlerts(for: store, isCurrent: isCurrent)
    }

    /// After everything was deleted. Reminders already on the Lock Screen still show
    /// the old amounts, so they go; so does anything pending. Then one more rebuild:
    /// it waits behind any rebuild that began before the delete (and may still add a
    /// reminder from it), then reads the empty store, leaves nothing pending and
    /// clears what was delivered meanwhile.
    static func forgetFinancialReminders(for store: MoneyStore) async {
        UserDefaults.standard.removeObject(forKey: limitLedgerKey)
        UserDefaults.standard.removeObject(forKey: DaysUnder.key)
        notifications.removeDelivered(await notifications.deliveredIdentifiers().filter(isFinancial))
        notifications.removePending(await notifications.pendingIdentifiers().filter(isFinancial))
        await reschedule(for: store)
    }

    /// One device-local ledger per cycle. Never stores amounts or category names.
    /// A jump directly to 100% subsumes the 80% notification.
    static func limitAlertThreshold(spent: Int, limit: Int, previous: Int) -> Int? {
        guard limit > 0, spent >= 0 else { return nil }
        if spent >= limit { return previous < 100 ? 100 : nil }
        // ceil(4/5 * limit), without overflow or floating-point rounding.
        let threshold = limit - limit / 5
        return spent >= threshold && previous < 80 ? 80 : nil
    }

    private struct LimitLedger: Codable {
        let cycle: Date
        var sent: [String: Int]
    }

    private static func rebuildLimitAlerts(for store: MoneyStore, isCurrent: () -> Bool) async {
        let defaults = UserDefaults.standard
        let pending = await notifications.pendingIdentifiers()
        guard isCurrent() else { return }
        guard defaults.bool(forKey: limitsKey), !store.isWriteBlocked, hasPlan(store) else {
            notifications.removePending(pending.filter { $0.hasPrefix(limitPrefix) })
            return
        }
        let cycle = store.plan.start
        var ledger = defaults.data(forKey: limitLedgerKey)
            .flatMap { try? JSONDecoder().decode(LimitLedger.self, from: $0) }
            ?? LimitLedger(cycle: cycle, sent: [:])
        if ledger.cycle != cycle { ledger = LimitLedger(cycle: cycle, sent: [:]) }
        let cyclePrefix = limitPrefix + String(cycle.timeIntervalSince1970) + "."
        notifications.removePending(pending.filter { $0.hasPrefix(limitPrefix) && !$0.hasPrefix(cyclePrefix) })
        // Coalesce simultaneous threshold crossings into one neutral alert.
        // Leave any excess for a later reschedule rather than flood the center.
        let limits = store.plan.categoryLimits.sorted { $0.key.rawValue < $1.key.rawValue }
        var crossed: [String: Int] = [:]
        for (category, limit) in limits {
            let key = category.rawValue
            if let level = limitAlertThreshold(spent: store.spent(on: category), limit: limit, previous: ledger.sent[key] ?? 0) {
                crossed[key] = level
            }
        }
        guard !crossed.isEmpty, isCurrent() else { return }
        let highest = crossed.values.max() ?? 80
        let locale = AppLanguage.activeEffectiveLocale()
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.localized("Spending limit update", locale: locale)
        content.body = highest == 100
            ? AppLanguage.localized("A category has reached its spending limit. Open Koppi to review.", locale: locale)
            : AppLanguage.localized("A category is approaching its spending limit. Open Koppi to review.", locale: locale)
        content.threadIdentifier = "category-limits"
        content.interruptionLevel = .passive
        content.targetContentIdentifier = "today"
        // Stable identifier for the same set of crossings, including a retry
        // after an interrupted write. Category IDs stay out of notification text.
        let signature = crossed.keys.sorted().map { key in
            key + ":" + String(crossed[key] ?? 0)
        }.joined(separator: "|")
        let id = cyclePrefix + signature
        let delivered = await notifications.deliveredIdentifiers()
        guard isCurrent(), store.plan.start == cycle, hasPlan(store), !store.isWriteBlocked,
              defaults.bool(forKey: limitsKey) else { return }
        do {
            if !pending.contains(id), !delivered.contains(id) {
                try await notifications.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            }
            // Record successful submission even if a newer rebuild is queued.
            // Erasure or a changed cycle must not resurrect the previous ledger.
            guard hasPlan(store), store.plan.start == cycle, !store.isWriteBlocked else {
                notifications.removePending([id])
                notifications.removeDelivered([id])
                return
            }
            for (key, level) in crossed { ledger.sent[key] = max(ledger.sent[key] ?? 0, level) }
            if let data = try? JSONEncoder().encode(ledger) { defaults.set(data, forKey: limitLedgerKey) }
        } catch {
            // A failed submission must not consume the threshold.
        }
    }

    static func hasPlan(_ store: MoneyStore) -> Bool {
        store.hasActivatedBudget
    }

    static func isPrivacyRedacted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: AppLock.storageKey) || defaults.bool(forKey: "today.maskBalances")
    }

    /// Everything that should be pending for what the store holds now.
    static func buildRequests(for store: MoneyStore, defaults: UserDefaults = .standard) -> [UNNotificationRequest] {
        guard hasPlan(store), !store.isWriteBlocked else { return [] }
        let redacted = isPrivacyRedacted(defaults: defaults)
        var requests: [UNNotificationRequest] = []
        if defaults.object(forKey: billsKey) as? Bool ?? true {
            requests += billRequests(for: store, redacted: redacted)
        }
        if defaults.object(forKey: morningKey) as? Bool ?? true, let morning = morningRequest(for: store, redacted: redacted) {
            requests.append(morning)
        }
        if defaults.object(forKey: eveningKey) as? Bool ?? true, let evening = eveningRequest(for: store, redacted: redacted) {
            requests.append(evening)
        }
        return requests
    }

    /// "Rent is due tomorrow. £550 is already counted in your daily number."
    static func billRequests(for store: MoneyStore, redacted: Bool = isPrivacyRedacted()) -> [UNNotificationRequest] {
        let unpaid = store.bills
            .filter { !$0.isPaid && $0.dueDate >= store.startOfToday }
            .sorted { $0.dueDate < $1.dueDate }
        let locale = AppLanguage.activeEffectiveLocale()
        var requests: [UNNotificationRequest] = []
        for bill in unpaid {
            if requests.count == maxBills { break }
            guard let dayBefore = store.calendar.date(byAdding: .day, value: -1, to: store.calendar.startOfDay(for: bill.dueDate)),
                  let fireDate = store.calendar.date(bySettingHour: billEveningHour, minute: 0, second: 0, of: dayBefore),
                  fireDate > store.now
            else { continue }

            let content = UNMutableNotificationContent()
            if redacted {
                content.title = AppLanguage.localized("Bill due tomorrow", locale: locale)
                content.body = AppLanguage.localized("Open Koppi to review your upcoming bill.", locale: locale)
            } else {
                content.title = AppLanguage.localized("\(bill.name) is due tomorrow", locale: locale)
                let amount = bill.amount.formatted(locale: locale)
                if bill.dueDate < store.plan.end, !store.allowance.isEstimate, store.forecast.isReliable, store.forecast.afterBills < 0 {
                    content.body = AppLanguage.localized("\(amount) is due tomorrow. Review your plan for a shortfall.", locale: locale)
                } else {
                    content.body = AppLanguage.localized("\(amount) is due tomorrow.", locale: locale)
                }
            }
            content.sound = .default
            content.threadIdentifier = "bills"
            content.interruptionLevel = .active
            content.relevanceScore = 0.8
            content.targetContentIdentifier = "today"
            requests.append(request(id: billPrefix + bill.id.uuidString, content: content, at: fireDate, calendar: store.calendar))
        }
        return requests
    }

    /// "Good morning. You can spend £53 today." Quiet: no sound, doesn't light the screen.
    static func morningRequest(for store: MoneyStore, redacted: Bool = isPrivacyRedacted()) -> UNNotificationRequest? {
        guard hasPlan(store), !store.isWriteBlocked else { return nil }
        let calendar = store.calendar
        guard let todayAtEight = calendar.date(bySettingHour: morningHour, minute: 0, second: 0, of: store.now) else { return nil }

        let fireDate: Date
        let amount: Int
        if todayAtEight > store.now {
            fireDate = todayAtEight
            amount = store.allowance.remainingToday
        } else {
            guard let tomorrowAtEight = calendar.date(byAdding: .day, value: 1, to: todayAtEight) else { return nil }
            let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: store.startOfToday) ?? store.startOfToday
            guard tomorrowStart < store.plan.end else { return nil }
            fireDate = tomorrowAtEight
            if redacted {
                amount = 0
            } else if let cached = store.lastWidgetSnapshot,
                      cached.day == store.startOfToday,
                      cached.isBiometricLockEnabled != true,
                      let cachedTomorrow = cached.tomorrowAmount {
                amount = cachedTomorrow
            } else {
                amount = AllowanceCalculator.compute(
                    plan: store.plan,
                    payments: store.payments.countedTowardDailyNumber(cards: store.cards),
                    bills: store.bills,
                    now: tomorrowStart,
                    calendar: calendar,
                    rates: store.rates
                ).dailyAmount
            }
        }

        let locale = AppLanguage.activeEffectiveLocale()
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.localized("Good morning", locale: locale)
        if redacted {
            content.body = AppLanguage.localized("Open Koppi to check today's allowance.", locale: locale)
        } else {
            let formatted = Money(minorUnits: amount, currencyCode: store.currencyCode).formatted(locale: locale)
            content.body = amount > 0
                ? AppLanguage.localized("You can spend \(formatted) today.", locale: locale)
                : AppLanguage.localized("Nothing left to spend today. Tomorrow's number is in the app.", locale: locale)
        }
        content.threadIdentifier = "daily"
        content.interruptionLevel = .passive
        content.relevanceScore = 0.3
        content.targetContentIdentifier = "today"
        return request(id: morningID, content: content, at: fireDate, calendar: calendar)
    }

    /// "You spent $14 today and $48 is left. Tomorrow's number: $52." At 21:00, quiet.
    /// Tonight's carries real numbers, rebuilt after every change. If 21:00 has
    /// passed, tomorrow's is neutral: nobody knows tomorrow's spending yet, and a
    /// guess would be worse than none. Either way it nudges to log what was missed.
    static func eveningRequest(for store: MoneyStore, redacted: Bool = isPrivacyRedacted(), forceTonight: Bool = false) -> UNNotificationRequest? {
        guard hasPlan(store), !store.isWriteBlocked else { return nil }
        let calendar = store.calendar
        guard let tonight = calendar.date(bySettingHour: eveningHour, minute: 0, second: 0, of: store.now) else { return nil }
        let locale = AppLanguage.activeEffectiveLocale()
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.localized("How today went", locale: locale)
        let neutral = AppLanguage.localized("Open Koppi to see today and add anything you missed.", locale: locale)

        let fireDate: Date
        if tonight > store.now || forceTonight {
            fireDate = tonight
            if redacted {
                content.body = neutral
            } else {
                let allowance = store.allowance
                let code = store.currencyCode
                func shown(_ value: Int) -> String { Money(minorUnits: value, currencyCode: code).formatted(locale: locale) }
                if allowance.spentToday <= 0 {
                    content.body = AppLanguage.localized("Nothing logged today. Add anything you spent so tomorrow's number is right.", locale: locale)
                } else if allowance.remainingToday >= 0 {
                    let spent = shown(allowance.spentToday)
                    let left = shown(allowance.remainingToday)
                    if let tomorrow = tomorrowNumber(for: store), tomorrow > 0 {
                        content.body = AppLanguage.localized("You spent \(spent) today and \(left) is left. Tomorrow's number: \(shown(tomorrow)).", locale: locale)
                    } else {
                        content.body = AppLanguage.localized("You spent \(spent) today and \(left) is left.", locale: locale)
                    }
                    let streak = DaysUnder.streak(ledger: DaysUnder.load(), today: allowance, todayLogged: true)
                    if streak >= 2 {
                        content.body += " " + AppLanguage.localized("\(streak) days in a row within your number.", locale: locale)
                    }
                } else {
                    let over = shown(allowance.spentToday - allowance.dailyAmount)
                    content.body = AppLanguage.localized("You went \(over) over today's number. Tomorrow starts fresh.", locale: locale)
                }
            }
        } else {
            guard let tomorrowNight = calendar.date(byAdding: .day, value: 1, to: tonight),
                  let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: store.startOfToday),
                  tomorrowStart < store.plan.end else { return nil }
            fireDate = tomorrowNight
            content.body = neutral
        }
        content.threadIdentifier = "daily"
        content.interruptionLevel = .passive
        content.relevanceScore = 0.3
        content.targetContentIdentifier = "today"
        return request(id: eveningID, content: content, at: fireDate, calendar: calendar)
    }

#if DEBUG
    /// Settings, debug only: shows tonight's recap in a few seconds, whatever the time is.
    static func debugEveningRecap(for store: MoneyStore) async {
        guard await notifications.isAllowed() else { _ = await requestPermission(); return }
        guard let real = eveningRequest(for: store, forceTonight: true) else { return }
        let content = (real.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        content.interruptionLevel = .active
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "evening-debug", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 8, repeats: false))
        try? await notifications.add(request)
    }

    /// Settings, debug only: pretends the last 5 closed days were within the number.
    static func debugStreak(for store: MoneyStore) {
        let today = store.calendar.startOfDay(for: store.now)
        let yesterday = store.calendar.date(byAdding: .day, value: -1, to: today) ?? today
        DaysUnder.save(DaysUnder.Ledger(through: yesterday, count: 5))
    }
#endif

    /// Tomorrow's daily number, if nothing else changes. The last day has none.
    static func tomorrowNumber(for store: MoneyStore) -> Int? {
        if let tomorrow = store.allowance.tomorrowAmount { return tomorrow }
        let calendar = store.calendar
        guard let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: store.startOfToday),
              tomorrowStart < store.plan.end else { return nil }
        return AllowanceCalculator.compute(
            plan: store.plan,
            payments: store.payments.countedTowardDailyNumber(cards: store.cards),
            bills: store.bills,
            now: tomorrowStart,
            calendar: calendar,
            rates: store.rates
        ).dailyAmount
    }

    /// Looks at the days that closed since the app last did, and keeps the count.
    static func advanceDaysUnder(for store: MoneyStore) {
        let counted = store.payments.countedTowardDailyNumber(cards: store.cards)
        let saved = DaysUnder.load()
        guard let next = DaysUnder.advance(saved, plan: store.plan, payments: counted, bills: store.bills,
                                           now: store.now, calendar: store.calendar, rates: store.rates),
              next != saved else { return }
        DaysUnder.save(next)
    }

    /// Remove notifications scheduled by older versions with introductory trials.
    static func clearLegacyTrialReminder() {
        center.removePendingNotificationRequests(withIdentifiers: [trialID])
        center.removeDeliveredNotifications(withIdentifiers: [trialID])
    }

    private static func request(id: String, content: UNNotificationContent, at date: Date, calendar: Calendar) -> UNNotificationRequest {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }
}

/// Runs one piece of work at a time. Calls while it runs don't queue up: the newest
/// replaces the rest and runs once, after it.
@MainActor
final class LatestOnly {
    typealias Work = @MainActor (_ isCurrent: () -> Bool) async -> Void

    private var generation = 0
    private var latest: Work?
    private var isRunning = false

    /// Returns at once when work is already running; that run will do this too.
    func run(_ work: @escaping Work) async {
        generation += 1
        latest = work
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        while let next = latest {
            latest = nil
            let current = generation
            await next { self.generation == current }
        }
    }
}

/// The parts of the notification center the bill and morning reminders use.
@MainActor
protocol ReminderCenter: AnyObject {
    func isAllowed() async -> Bool
    func pendingIdentifiers() async -> [String]
    func deliveredIdentifiers() async -> [String]
    func removePending(_ identifiers: [String])
    func removeDelivered(_ identifiers: [String])
    func add(_ request: UNNotificationRequest) async throws
}

@MainActor
final class SystemReminderCenter: ReminderCenter {
    private var center: UNUserNotificationCenter { .current() }

    func isAllowed() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    func pendingIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    func deliveredIdentifiers() async -> [String] {
        await center.deliveredNotifications().map(\.request.identifier)
    }

    func removePending(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func removeDelivered(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }
}
