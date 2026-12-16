import UIKit

/// Home Screen quick actions (touch and hold the app icon). Short, predictable
/// titles: each says exactly what opens.
enum QuickAction: String, CaseIterable {
    case add = "com.dantopspin.moneyapp.add"
    case voice = "com.dantopspin.moneyapp.voice"
    case snap = "com.dantopspin.moneyapp.snap"
    case checkList = "com.dantopspin.moneyapp.checklist"

    private var title: String {
        switch self {
        case .add: String(localized: "Add a payment")
        case .voice: String(localized: "Say payments")
        case .snap: String(localized: "Snap it")
        case .checkList: String(localized: "Check list")
        }
    }

    private var systemImage: String {
        switch self {
        case .add: "plus"
        case .voice: "mic"
        case .snap: "camera"
        case .checkList: "tray"
        }
    }

    var shortcutItem: UIApplicationShortcutItem {
        UIApplicationShortcutItem(
            type: rawValue,
            localizedTitle: title,
            localizedSubtitle: nil,
            icon: UIApplicationShortcutIcon(systemImageName: systemImage)
        )
    }

    /// Set as the app goes to the background, as Apple recommends.
    /// Empty until onboarding is done, so the icon doesn't offer screens that can't open yet.
    @MainActor
    static func install(isReady: Bool) {
        UIApplication.shared.shortcutItems = isReady ? allCases.map(\.shortcutItem) : []
    }
}
