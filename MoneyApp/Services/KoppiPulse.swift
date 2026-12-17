import ActivityKit
import Foundation

/// Best-effort local Live Activity following a durably captured payment.
/// No push token, server, payment write or automatic confirmation.
@MainActor
enum KoppiPulse {
    static let storageKey = "koppi.pulse.enabled"
    static let reminderLifetime: TimeInterval = 300

    static func isEligible(defaults: UserDefaults, isPro: Bool, hasPending: Bool,
                           isWriteBlocked: Bool, activitiesAllowed: Bool) -> Bool {
        defaults.bool(forKey: storageKey) &&
            defaults.bool(forKey: "hasFinishedOnboarding") &&
            !defaults.bool(forKey: AppLock.storageKey) &&
            !defaults.bool(forKey: "today.maskBalances") &&
            isPro && hasPending && !isWriteBlocked && activitiesAllowed
    }

    static func afterCapture(store: MoneyStore, generation: UUID) async {
        let isPro = await PurchaseManager.hasActiveProEntitlement()
        guard !Task.isCancelled, generation == store.ledgerGeneration,
              isEligible(defaults: .standard, isPro: isPro, hasPending: !store.checkItems.isEmpty,
                         isWriteBlocked: store.isWriteBlocked,
                         activitiesAllowed: ActivityAuthorizationInfo().areActivitiesEnabled) else { return }
        let expires = Date.now.addingTimeInterval(reminderLifetime)
        let content = content(pendingCount: store.checkItems.count, expiresAt: expires)
        // One reminder at a time: a later capture updates its count.
        if let running = running.first {
            await running.update(content)
            return
        }
        // Unsupported environments or denied authorization must not fail capture.
        _ = try? Activity.request(attributes: KoppiPulseAttributes(), content: content, pushType: nil)
    }

    /// Called whenever the Check list changes.
    static func checkListChanged(in store: MoneyStore) {
        guard !running.isEmpty else { return }
        Task { await refresh(store: store) }
    }

    /// Updates the count, or ends the reminder once there is nothing to show.
    /// Pass `endExpired` when the app becomes active: iOS offers no timer that
    /// removes a Live Activity from the Dynamic Island while the app is closed.
    static func refresh(store: MoneyStore, endExpired: Bool = false, defaults: UserDefaults = .standard) async {
        let count = store.checkItems.count
        let hidden = !defaults.bool(forKey: storageKey) ||
            defaults.bool(forKey: AppLock.storageKey) ||
            defaults.bool(forKey: "today.maskBalances")
        for activity in running {
            let state = activity.content.state
            if count == 0 || hidden || (endExpired && state.expiresAt <= .now) {
                await activity.end(nil, dismissalPolicy: .immediate)
            } else if state.pendingCount != count {
                await activity.update(content(pendingCount: count, expiresAt: state.expiresAt))
            }
        }
    }

    private static var running: [Activity<KoppiPulseAttributes>] {
        Activity<KoppiPulseAttributes>.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }
    }

    private static func content(pendingCount: Int, expiresAt: Date) -> ActivityContent<KoppiPulseAttributes.ContentState> {
        ActivityContent(state: .init(expiresAt: expiresAt, pendingCount: pendingCount),
                        staleDate: expiresAt, relevanceScore: 0)
    }

    static func endAll() async {
        for activity in Activity<KoppiPulseAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
