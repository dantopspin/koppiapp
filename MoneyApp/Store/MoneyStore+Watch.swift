import Foundation

/// Watch payments that reached the iPhone but are not recorded yet (the app was locked,
/// or no matching card existed). Kept in a protected file so nothing is lost.
enum WatchInbox {
    private struct Stored: Codable {
        var pending: [WatchExpense] = []
        var acknowledged: [UUID] = []
    }

    private static var url: URL? {
        try? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "WatchInbox.json")
    }

    private static func load() -> Stored {
        guard let url, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored() }
        return stored
    }

    private static func save(_ stored: Stored) {
        guard let url, let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static var pending: [WatchExpense] { load().pending }
    static var acknowledged: [UUID] { load().acknowledged }

    static func enqueue(_ item: WatchExpense) {
        var stored = load()
        guard !stored.pending.contains(where: { $0.id == item.id }),
              !stored.acknowledged.contains(item.id) else { return }
        stored.pending.append(item)
        // A week is long enough for any honest delay; never grow without a bound.
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 3600)
        stored.pending = Array(stored.pending.filter { $0.date > cutoff }.suffix(200))
        save(stored)
    }

    /// `ids` are finished: recorded, or impossible to record. Remember them for the watch.
    static func finish(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var stored = load()
        stored.pending.removeAll { ids.contains($0.id) }
        stored.acknowledged = Array((stored.acknowledged + ids).suffix(50))
        save(stored)
    }
}

extension MoneyStore {
    /// What the watch shows, built from the same numbers as the widget.
    func watchPayload(from snapshot: WidgetSnapshot) -> WatchPayload {
        guard snapshot.allowsFinancialPresentation else { return .unavailable(locked: true) }
        let presets: [WatchPayload.Preset] = (snapshot.quickAddPresets ?? [])
            .filter { $0.currencyCode == snapshot.currencyCode }
            .prefix(3)
            .map { WatchPayload.Preset(id: $0.id, title: $0.title, amountMinorUnits: $0.amountMinorUnits, categoryRaw: $0.categoryRaw) }
        let choices: [WatchPayload.CategoryChoice] = categories(isIncome: false)
            .prefix(10)
            .map { WatchPayload.CategoryChoice(raw: $0.rawValue, name: categoryName($0)) }
        return WatchPayload(
            currencyCode: snapshot.currencyCode,
            fractionDigits: snapshot.fractionDigits,
            dailyAmount: snapshot.dailyAmount,
            remainingToday: snapshot.remainingToday,
            tomorrowAmount: snapshot.tomorrowAmount,
            hasPlan: snapshot.hasPlan ?? true,
            isLocked: false,
            presets: presets,
            categories: choices,
            acknowledgedIDs: WatchInbox.acknowledged
        )
    }

    /// Records the payments typed on the watch, through the same checks as every other payment.
    /// Anything that cannot be recorded yet stays queued.
    @discardableResult
    func drainPendingWatchExpenses() -> Int {
        guard !isWriteBlocked, !sharing.isActive, !AppLock.shared.isLocked else { return 0 }
        let queued = WatchInbox.pending
        guard !queued.isEmpty else { return 0 }

        let prior = snapshot
        let deletedIDs = Set(deletedPaymentIDs)
        var recordedIDs = Set(payments.map(\.id))
        var finished: Set<UUID> = []
        var added = 0
        var needsOpeningCashRefresh = false

        for item in queued {
            // Already saved, or deleted on purpose: never bring it back.
            if deletedIDs.contains(item.id) || recordedIDs.contains(item.id) {
                finished.insert(item.id)
                continue
            }
            guard item.amountMinorUnits > 0,
                  let category = SpendCategory(rawValue: item.categoryRaw),
                  categories(isIncome: false).contains(category) else {
                finished.insert(item.id)
                continue
            }
            let targetCard = defaultCard.flatMap { $0.currencyCode == item.currencyCode ? $0 : nil }
                ?? activeCards.first(where: { $0.isSpendable && $0.currencyCode == item.currencyCode })
                ?? activeCards.first(where: { $0.currencyCode == item.currencyCode })
            guard let card = targetCard else { continue } // keep it until a matching card exists

            let note = item.title == categoryName(category) ? "" : item.title
            let payment = Payment(
                id: item.id,
                kind: .moneyOut,
                amount: Money(minorUnits: item.amountMinorUnits, currencyCode: item.currencyCode),
                category: category,
                cardID: card.id,
                note: note,
                date: item.date
            )
            guard let validated = validatedPayment(payment) else { continue }
            let valued = withPlanAmount(validated)
            payments.append(valued)
            recordedIDs.insert(item.id)
            finished.insert(item.id)
            added += 1
            if valued.date < plan.start { needsOpeningCashRefresh = true }
        }

        guard added > 0 else {
            WatchInbox.finish(finished)
            return 0
        }
        if needsOpeningCashRefresh {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }
        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            return 0 // nothing was kept; the whole queue stays for the next try
        }
        WatchInbox.finish(finished)
        if writer == nil { publishWidgetSnapshot() }
        return added
    }
}
