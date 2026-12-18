import Foundation
import Observation
import WatchConnectivity

/// What the watch knows, and how it talks to the iPhone.
@MainActor
@Observable
final class WatchModel: NSObject {
    static let shared = WatchModel()

    private(set) var payload: WatchPayload?
    /// Payments typed here that the iPhone has not confirmed yet. They count against
    /// today's number right away, so the wrist never shows stale money.
    private(set) var pending: [WatchExpense] = []
    /// Set for a moment after adding, to show the "added" screen.
    var confirmation: Confirmation?

    struct Confirmation: Identifiable, Equatable {
        let id = UUID()
        let added: Int
        let remaining: Int
    }

    private let payloadKey = "lastPayload"
    private let pendingKey = "pendingExpenses"

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: payloadKey) {
            payload = try? JSONDecoder().decode(WatchPayload.self, from: data)
        }
        if let data = UserDefaults.standard.data(forKey: pendingKey) {
            pending = (try? JSONDecoder().decode([WatchExpense].self, from: data)) ?? []
        }
    }

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    /// Today's number after the payments still waiting for the iPhone.
    var remainingNow: Int {
        guard let payload else { return 0 }
        return payload.remainingToday - pending.reduce(0) { $0 + $1.amountMinorUnits }
    }

    func add(amountMinorUnits: Int, categoryRaw: String, title: String) {
        guard let payload, amountMinorUnits > 0 else { return }
        let expense = WatchExpense(id: UUID(), amountMinorUnits: amountMinorUnits,
                                   currencyCode: payload.currencyCode, categoryRaw: categoryRaw,
                                   title: title, date: .now)
        pending.append(expense)
        savePending()
        if let data = try? JSONEncoder().encode(expense) {
            // Queued by the system: it arrives in order, even if the iPhone is away right now.
            WCSession.default.transferUserInfo([WatchExpense.userInfoKey: data])
            // Instant copy when the iPhone app is awake. The queued one above is the backup; duplicates are ignored.
            if WCSession.default.isReachable {
                WCSession.default.sendMessage([WatchExpense.userInfoKey: data], replyHandler: nil, errorHandler: nil)
            }
        }
        confirmation = Confirmation(added: amountMinorUnits, remaining: remainingNow)
    }

    fileprivate func apply(_ data: Data) {
        guard let next = try? JSONDecoder().decode(WatchPayload.self, from: data) else { return }
        payload = next
        UserDefaults.standard.set(data, forKey: payloadKey)
        let confirmed = Set(next.acknowledgedIDs)
        let weekAgo = Date.now.addingTimeInterval(-7 * 24 * 3600)
        pending.removeAll { confirmed.contains($0.id) || $0.date < weekAgo }
        savePending()
    }

    private func savePending() {
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: pendingKey)
        }
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated,
              let data = session.receivedApplicationContext[WatchPayload.contextKey] as? Data else { return }
        Task { @MainActor in self.apply(data) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext[WatchPayload.contextKey] as? Data else { return }
        Task { @MainActor in self.apply(data) }
    }
}
