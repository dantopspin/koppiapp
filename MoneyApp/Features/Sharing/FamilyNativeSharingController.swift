@preconcurrency import CloudKit
import SwiftUI
import UIKit

/// A native owner-only controller. The ticket must come from beginSystemSharing;
/// the session retains the operation fence until SwiftUI reports dismissal.
/// Callbacks are hints, not proof of the server-side result.
@MainActor
struct FamilyNativeSharingController: UIViewControllerRepresentable {
    enum Event { case saved, stopped, failed }
    let ticket: FamilyCloudSession.SystemSharingTicket
    let onEvent: @MainActor (Event) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEvent: onEvent) }

    func makeUIViewController(context: Context) -> UICloudSharingController {
        let controller = UICloudSharingController(share: ticket.share, container: CKContainer(identifier: ticket.containerID))
        controller.availablePermissions = [.allowPrivate, .allowReadOnly, .allowReadWrite]
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UICloudSharingController, context: Context) {
        context.coordinator.onEvent = onEvent
    }

    @MainActor
    final class Coordinator: NSObject, UICloudSharingControllerDelegate {
        var onEvent: @MainActor (Event) -> Void
        init(onEvent: @escaping @MainActor (Event) -> Void) { self.onEvent = onEvent }

        func itemTitle(for controller: UICloudSharingController) -> String? {
            String(localized: "Family space", table: "FamilyUI")
        }
        func cloudSharingControllerDidSaveShare(_ controller: UICloudSharingController) {
            onEvent(.saved)
        }
        func cloudSharingControllerDidStopSharing(_ controller: UICloudSharingController) {
            onEvent(.stopped)
        }
        func cloudSharingController(_ controller: UICloudSharingController, failedToSaveShareWithError error: any Error) {
            // Never expose raw CloudKit errors, invite URLs, or identities.
            onEvent(.failed)
        }
    }
}
