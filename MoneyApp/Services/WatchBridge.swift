import Foundation
import WatchConnectivity

/// The iPhone's end of the Apple Watch link.
/// iPhone to watch: the latest numbers, as an application context (only the newest is kept).
/// Watch to iPhone: each payment as a queued user-info transfer, delivered in order even
/// when the phone was out of reach at the time.
@MainActor
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    /// The store that receives watch payments. Set by the app; falls back to the real ledger.
    var store: MoneyStore?

    private var lastPayload: WatchPayload?
    private var lastSent: WatchPayload?

    private var session: WCSession? { WCSession.isSupported() ? WCSession.default : nil }

    func start() {
        guard let session, session.delegate == nil else { return }
        session.delegate = self
        session.activate()
    }

    func publish(_ payload: WatchPayload) {
        lastPayload = payload
        push(force: false)
    }

    private func push(force: Bool) {
        guard let session, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled,
              let payload = lastPayload else { return }
        guard force || payload != lastSent else { return }
        guard let data = try? JSONEncoder().encode(payload) else { return }
        do {
            try session.updateApplicationContext([WatchPayload.contextKey: data])
            lastSent = payload
        } catch {
            // Try again at the next change; the watch keeps showing its last numbers meanwhile.
        }
    }

    fileprivate func receive(_ expense: WatchExpense) {
        WatchInbox.enqueue(expense)
        (store ?? MoneyStore.shared).drainPendingWatchExpenses()
    }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        Task { @MainActor in
            (self.store ?? MoneyStore.shared).drainPendingWatchExpenses()
            self.push(force: true)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // After the user switches watches, the session must be activated again.
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.push(force: true) }
    }

    /// Instant delivery while both apps are awake. The queued copy (didReceiveUserInfo) is the backup;
    /// recording is idempotent by payment id, so getting both is harmless.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let data = message[WatchExpense.userInfoKey] as? Data,
              let expense = try? JSONDecoder().decode(WatchExpense.self, from: data) else { return }
        Task { @MainActor in self.receive(expense) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let data = userInfo[WatchExpense.userInfoKey] as? Data,
              let expense = try? JSONDecoder().decode(WatchExpense.self, from: data) else { return }
        Task { @MainActor in self.receive(expense) }
    }
}
