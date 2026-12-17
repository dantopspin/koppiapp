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
        let next = content(pendingCount: store.checkItems.count, expiresAt: expires)
        // One reminder at a time: a later capture updates its count.
        if await updateRunning(next) { return }
        // Unsupported environments or denied authorization must not fail capture.
        _ = try? Activity.request(attributes: KoppiPulseAttributes(), content: next, pushType: nil)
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
        await apply(count: count, hidden: hidden, endExpired: endExpired)
    }

    // Activity isn't Sendable, so each one is read and changed off the main actor,
    // without ever crossing between actors.

    private nonisolated static var running: [Activity<KoppiPulseAttributes>] {
        Activity<KoppiPulseAttributes>.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }
    }

    /// False when there is no reminder to update.
    private nonisolated static func updateRunning(
        _ content: ActivityContent<KoppiPulseAttributes.ContentState>
    ) async -> Bool {
        guard let current = running.first else { return false }
        await current.update(content)
        return true
    }

    private nonisolated static func apply(count: Int, hidden: Bool, endExpired: Bool) async {
        for activity in running {
            let state = activity.content.state
            if count == 0 || hidden || (endExpired && state.expiresAt <= .now) {
                await activity.end(nil, dismissalPolicy: .immediate)
            } else if state.pendingCount != count {
                await activity.update(content(pendingCount: count, expiresAt: state.expiresAt))
            }
        }
    }

    private nonisolated static func content(
        pendingCount: Int, expiresAt: Date
    ) -> ActivityContent<KoppiPulseAttributes.ContentState> {
        ActivityContent(state: .init(expiresAt: expiresAt, pendingCount: pendingCount),
                        staleDate: expiresAt, relevanceScore: 0)
    }

    nonisolated static func endAll() async {
        for activity in Activity<KoppiPulseAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
