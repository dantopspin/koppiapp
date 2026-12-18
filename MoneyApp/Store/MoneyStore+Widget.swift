import Foundation
import WidgetKit

extension MoneyStore {
    var widgetSnapshot: WidgetSnapshot {
        let isPrivacyRedacted = UserDefaults.standard.bool(forKey: AppLock.storageKey)
            || UserDefaults.standard.bool(forKey: "today.maskBalances")
        if isPrivacyRedacted || !hasActivatedBudget {
            return WidgetSnapshot(
                day: startOfToday,
                currencyCode: currencyCode,
                fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode),
                dailyAmount: 0,
                remainingToday: 0,
                tomorrowAmount: nil,
                tomorrowRemainingPool: nil,
                daysUntilPayday: 0,
                nextBillName: nil,
                nextBillAmount: nil,
                nextBillDue: nil,
                cycleEnd: plan.end,
                isEstimate: false,
                hasPlan: hasActivatedBudget && !activeCards.isEmpty,
                goals: [],
                upcomingSubscriptions: [],
                quickAddPresets: [],
                isBiometricLockEnabled: isPrivacyRedacted
            )
        }
        let today = allowance
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday
        var tomorrowPlan = plan
        if tomorrowStart < plan.end, let cutoff = calendar.date(byAdding: .day, value: 1, to: tomorrowStart),
           let limit = CycleRoller.limit(for: plan, payments: payments, cards: cards, incomeBefore: cutoff) {
            tomorrowPlan.limit = limit
        }
        let tomorrowResult = tomorrowStart < plan.end
            ? AllowanceCalculator.computeWithPool(plan: tomorrowPlan, payments: payments.countedTowardDailyNumber(cards: cards), bills: bills,
                                                  now: tomorrowStart, calendar: calendar, rates: rates)
            : nil
        let tomorrow = tomorrowResult?.allowance.dailyAmount
        let tomorrowPool = tomorrowResult?.remainingPool
        let nextBill = upcomingBills.first
        var goalSummaries: [WidgetSnapshot.GoalSummary] = []
        for goal in savingsGoals {
            guard let account = goalAccount(goal), let balance = availableBalance(of: account) else { continue }
            let saved = max(0, balance.minorUnits)
            goalSummaries.append(WidgetSnapshot.GoalSummary(
                id: goal.id,
                name: WidgetSnapshot.boundedDisplayText(goal.name),
                savedMinorUnits: saved,
                targetMinorUnits: goal.target.minorUnits,
                currencyCode: goal.target.currencyCode,
                fractionDigits: CurrencyInfo.fractionDigits(for: goal.target.currencyCode),
                targetDate: goal.deadline
            ))
            if goalSummaries.count == WidgetSnapshot.maximumGoalSummaries { break }
        }
        var seenSeries = Set<UUID>()
        let subscriptionRenewals: [WidgetSnapshot.SubscriptionRenewal] = bills
            .filter { $0.isSubscription == true && !$0.isPaid && $0.seriesClosed != true }
            .sorted { $0.dueDate < $1.dueDate }
            .filter { seenSeries.insert($0.recurringID).inserted }
            .prefix(4)
            .map { bill in
                WidgetSnapshot.SubscriptionRenewal(
                    id: bill.id,
                    name: WidgetSnapshot.boundedDisplayText(bill.name),
                    amountMinorUnits: bill.amount.minorUnits,
                    currencyCode: bill.amount.currencyCode,
                    fractionDigits: CurrencyInfo.fractionDigits(for: bill.amount.currencyCode),
                    dueDate: bill.dueDate
                )
            }
        var quickAddPresets: [WidgetSnapshot.QuickAddPreset] = []
        for fav in favoritePayments {
            let title = fav.note.isEmpty ? categoryName(fav.category) : fav.note
            // Never truncate a title used to authorize a queued capture.
            guard title.utf8.count <= WidgetSnapshot.maximumPresetTitleBytes else { continue }
            quickAddPresets.append(WidgetSnapshot.QuickAddPreset(
                id: fav.id,
                title: title,
                amountMinorUnits: fav.amount.minorUnits,
                currencyCode: fav.amount.currencyCode,
                fractionDigits: CurrencyInfo.fractionDigits(for: fav.amount.currencyCode),
                categoryRaw: fav.category.rawValue
            ))
            if quickAddPresets.count == 3 { break }
        }
        return WidgetSnapshot(
            day: startOfToday,
            currencyCode: currencyCode,
            fractionDigits: CurrencyInfo.fractionDigits(for: currencyCode),
            dailyAmount: today.dailyAmount,
            remainingToday: today.remainingToday,
            tomorrowAmount: tomorrow,
            tomorrowRemainingPool: tomorrowPool,
            daysUntilPayday: daysUntilPayday,
            nextBillName: nextBill.map { WidgetSnapshot.boundedDisplayText($0.name) },
            nextBillAmount: nextBill.flatMap { bill in
                bill.amount.currencyCode == currencyCode ? bill.amount.minorUnits : bill.planValuation?.minorUnits
            },
            nextBillDue: nextBill?.dueDate,
            cycleEnd: plan.end,
            isEstimate: today.isEstimate,
            hasPlan: hasActivatedBudget && !activeCards.isEmpty,
            goals: goalSummaries,
            upcomingSubscriptions: subscriptionRenewals,
            quickAddPresets: quickAddPresets,
            isBiometricLockEnabled: UserDefaults.standard.bool(forKey: "appLockEnabled"),
            ledgerID: widgetLedgerID
        )
    }

    /// Writes the widget's numbers and asks WidgetKit to redraw, only when they changed.
    func publishWidgetSnapshot() {
        guard !isWriteBlocked else {
            invalidateWidgetPublication()
            return
        }
        var snapshot = widgetSnapshot
        if !UserDefaults.standard.bool(forKey: "hasFinishedOnboarding") { snapshot.hasPlan = false }
        guard snapshot != (lastWidgetSnapshot ?? WidgetSnapshot.load()) else { return }
        do {
            try snapshot.save()
        } catch {
            // Never leave a known-unredacted cache as the intended privacy state.
            // Removal and timeline reload are best effort, not an OS redaction guarantee.
            invalidateWidgetPublication()
            return
        }
        lastWidgetSnapshot = snapshot
        reloadFinancialWidgets()
        WatchBridge.shared.publish(watchPayload(from: snapshot))
    }

    private func invalidateWidgetPublication() {
        try? WidgetSnapshot.invalidatePublishedSnapshot()
        lastWidgetSnapshot = nil
        reloadFinancialWidgets()
        WatchBridge.shared.publish(.unavailable(locked: false))
    }

    private func reloadFinancialWidgets() {
        // Only our widget's timeline: cheaper on WidgetKit's reload budget.
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.goalsWidgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.subscriptionsWidgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.quickAddWidgetKind)
    }

    /// A built-in category title is presentation, not stable preset identity.
    /// Accept titles from supported UI languages after a language change, while
    /// retaining exact matching for user-authored notes and custom category names.
    func widgetRequestTitleMatches(_ title: String, preset: FavoritePayment) -> Bool {
        if !preset.note.isEmpty { return title == preset.note }
        if title == categoryName(preset.category) { return true }
        guard SpendCategory.allCases.contains(preset.category) else { return false }
        return ["en", "ru"].contains { language in
            title == categoryName(preset.category, locale: Locale(identifier: language))
        }
    }

    /// Drains any pending interactive quick-add requests through full MoneyStore validation.
    /// - Enforces biometric lock (refuses to drain while locked).
    /// - Validates live preset identity against `favoritePayments`.
    /// - Uses `item.id` as `Payment.id` for crash-safe idempotency.
    /// - Retains failed entries instead of discarding them.
    @discardableResult
    func drainPendingWidgetQuickAdds(
        in directory: URL? = nil,
        isBiometricLocked: Bool? = nil
    ) -> Int {
        guard !isWriteBlocked, !sharing.isActive,
              let directory = directory ?? SharedContainer.appGroupURL?.appending(path: "QuickAddQueue", directoryHint: .isDirectory) else { return 0 }
        let locked = isBiometricLocked ?? (self === MoneyStore.shared ? AppLock.shared.isLocked : false)
        guard !locked else { return 0 }

        let queued = PendingWidgetQuickAdd.loadQueue(in: directory)
        guard !queued.isEmpty else { return 0 }

        let prior = snapshot
        var drainedIDs: [UUID] = []
        var alreadyRecordedIDs: [UUID] = []
        var needsOpeningCashRefresh = false

        let deletedIDs = Set(deletedPaymentIDs)
        var recordedIDs = Set(payments.map(\.id))
        for item in queued {
            // Bound one durable commit without dropping unresolved or remaining files.
            if drainedIDs.count + alreadyRecordedIDs.count >= 128 { break }
            // A request already saved or explicitly deleted must never be replayed.
            if item.ledgerID != widgetLedgerID || deletedIDs.contains(item.id) || recordedIDs.contains(item.id) {
                alreadyRecordedIDs.append(item.id)
                continue
            }
            // Validate live preset identity, exact payload, and positive amount.
            guard item.amountMinorUnits > 0,
                  let livePreset = favoritePayments.first(where: { $0.id == item.presetID }),
                  livePreset.amount.currencyCode == item.currencyCode,
                  livePreset.amount.minorUnits == item.amountMinorUnits,
                  livePreset.category.rawValue == item.categoryRaw,
                  widgetRequestTitleMatches(item.title, preset: livePreset),
                  categories(isIncome: false).contains(livePreset.category) else {
                // Never substitute edited preset data or silently discard an unresolved request.
                continue
            }
            let targetCard = defaultCard.flatMap { $0.currencyCode == livePreset.amount.currencyCode ? $0 : nil }
                ?? activeCards.first(where: { $0.isSpendable && $0.currencyCode == livePreset.amount.currencyCode })
                ?? activeCards.first(where: { $0.currencyCode == livePreset.amount.currencyCode })
            guard let card = targetCard else { continue } // Retain entry until a matching active card exists.

            let payment = Payment(
                id: item.id,
                kind: .moneyOut,
                amount: livePreset.amount,
                category: livePreset.category,
                cardID: card.id,
                note: livePreset.note,
                date: item.requestedAt
            )
            guard let validated = validatedPayment(payment) else { continue }

            let valued = withPlanAmount(validated)
            payments.append(valued)
            recordedIDs.insert(item.id)
            drainedIDs.append(item.id)
            if valued.date < plan.start {
                needsOpeningCashRefresh = true
            }
        }

        // Remove queue files for items already present in the ledger.
        for id in alreadyRecordedIDs {
            try? PendingWidgetQuickAdd.remove(id: id, in: directory)
        }

        guard !drainedIDs.isEmpty else { return 0 }

        if needsOpeningCashRefresh {
            refreshOpeningCash()
            clampSetAsideToAvailable()
        }

        do {
            try commitPaymentChanges(restoring: prior)
        } catch {
            // Leave the entire queue available for a retry.
            return 0
        }
        for id in drainedIDs {
            try? PendingWidgetQuickAdd.remove(id: id, in: directory)
        }
        if writer == nil { publishWidgetSnapshot() }
        return drainedIDs.count
    }
}
