import Foundation
import UserNotifications

/// What happened to the last Wallet automation run, so Settings can show that the
/// setup works, and a notification when a payment could not be added.
/// Holds no amounts or merchants.
@MainActor
enum ApplePayCaptureLog {
    static let dateKey = "applePay.lastCapture.date"
    static let succeededKey = "applePay.lastCapture.succeeded"

    static func record(succeeded: Bool, at date: Date = .now, defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: dateKey)
        defaults.set(succeeded, forKey: succeededKey)
    }

    static func last(defaults: UserDefaults = .standard) -> (date: Date, succeeded: Bool)? {
        guard let date = defaults.object(forKey: dateKey) as? Date else { return nil }
        return (date, defaults.bool(forKey: succeededKey))
    }

    /// Returns false when notifications are off, so the caller can let Shortcuts report the error.
    static func notifyFailure() async -> Bool {
        guard await Reminders.isAllowed() else { return false }
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.localized("Payment not added")
        content.body = AppLanguage.localized("Koppi couldn't add an Apple Pay payment. Open Koppi and add it.")
        content.sound = .default
        let request = UNNotificationRequest(identifier: "applePay.failed.\(UUID().uuidString)", content: content, trigger: nil)
        do {
            try await Reminders.notifications.add(request)
            return true
        } catch {
            return false
        }
    }
}
