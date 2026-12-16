import Foundation

/// The App Group both the app and the widget read and write.
/// Add the same group to both targets under Signing & Capabilities → App Groups.
enum SharedContainer {
    static let appGroupID = "group.com.dantopspin.moneyapp"

    /// A missing entitlement must not be mistaken for shared storage by a cross-process writer.
    static var appGroupURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Falls back to the app's own Documents folder when the App Group isn't set
    /// up yet, so the app still works (the widget just shows its placeholder).
    static var url: URL {
        appGroupURL ?? URL.documentsDirectory
    }
}
