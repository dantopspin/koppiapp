@preconcurrency import CloudKit
import UIKit

/// Optional scene bridge. Integrate into the destination's existing app/scene
/// delegates rather than installing a competing App or replacing its routes.
/// None of these callbacks automatically accept a share or start CloudKit.
@MainActor
enum FamilyShareSceneBridge {
    static func receive(_ options: UIScene.ConnectionOptions) {
        guard let metadata = options.cloudKitShareMetadata else { return }
        receive(metadata)
    }

    static func receive(_ metadata: CKShare.Metadata) {
        FamilyInvitationInbox.shared.receive(metadata)
    }

    /// Use only if the destination has no existing custom scene delegate.
    /// Otherwise forward the two callbacks below from that delegate instead.
    static func configuration(for session: UISceneSession) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = FamilyShareSceneDelegate.self
        return config
    }
}

@MainActor
final class FamilyShareSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        FamilyShareSceneBridge.receive(connectionOptions)
    }

    func windowScene(_ windowScene: UIWindowScene,
                     userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        FamilyShareSceneBridge.receive(cloudKitShareMetadata)
    }
}

/// Only use this adapter when there is no existing UIApplicationDelegate.
/// Existing apps should compose the bridge in their own delegate.
@MainActor
final class FamilyShareApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        FamilyShareSceneBridge.receive(options)
        return FamilyShareSceneBridge.configuration(for: connectingSceneSession)
    }
}
