@preconcurrency import CloudKit
import Foundation
import Observation

/// Bridge target for the future native scene delegate and join screen. A cold
/// launch can enqueue metadata before the UI exists. Merely receiving a link
/// never calls CKContainer.accept or opens a Family ledger. No URLs, identity
/// data or invite metadata are logged/persisted here.
@MainActor @Observable
final class FamilyInvitationInbox {
    /// UIKit delivers cold-launch metadata before the SwiftUI root exists.
    /// Root and delegates use this same in-memory inbox, never a second one.
    static let shared = FamilyInvitationInbox()

    struct Invitation: Identifiable {
        let id: UUID
        let containerIdentifier: String
        let shareRecordID: CKRecord.ID
        let metadata: CKShare.Metadata?
    }

    private(set) var pending: [Invitation] = []
    private(set) var requiresRetry = false

    func receive(_ metadata: CKShare.Metadata) {
        receive(containerIdentifier: metadata.containerIdentifier,
                shareRecordID: metadata.share.recordID,
                metadata: metadata)
    }

    func receive(containerIdentifier: String, shareRecordID: CKRecord.ID, metadata: CKShare.Metadata? = nil) {
        if let index = pending.firstIndex(where: {
            $0.containerIdentifier == containerIdentifier &&
            $0.shareRecordID == shareRecordID
        }) {
            let prior = pending[index]
            pending[index] = Invitation(id: prior.id, containerIdentifier: containerIdentifier,
                                        shareRecordID: shareRecordID, metadata: metadata)
            return
        }
        guard pending.count < 16 else {
            // Surface a retry request instead of silently treating receipt
            // as success. The user can reopen the original invitation.
            requiresRetry = true
            return
        }
        pending.append(Invitation(id: UUID(), containerIdentifier: containerIdentifier,
                                  shareRecordID: shareRecordID, metadata: metadata))
    }

    /// Remove only after explicit dismissal or confirmed accepted/bootstrap.
    func remove(_ id: UUID) { pending.removeAll { $0.id == id } }

    /// Account change/logout or opted-out sharing clears all unaccepted links.
    func clear() {
        pending.removeAll()
        requiresRetry = false
    }
}
