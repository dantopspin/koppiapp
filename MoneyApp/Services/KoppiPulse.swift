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
        let now = Date.now
        let existing = Activity<KoppiPulseAttributes>.activities
        // One generic reminder at a time. Do not recreate a dismissed activity
        // on a replay within this call; the captured ledger remains authoritative.
        guard existing.isEmpty else { return }
        let expires = now.addingTimeInterval(reminderLifetime)
        let content = ActivityContent(state: KoppiPulseAttributes.ContentState(expiresAt: expires),
                                      staleDate: expires, relevanceScore: 0)
        // Unsupported environments or denied authorization must not fail capture.
        _ = try? Activity.request(attributes: KoppiPulseAttributes(), content: content, pushType: nil)
    }

    static func endAll() async {
        for activity in Activity<KoppiPulseAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
