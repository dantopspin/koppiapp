@preconcurrency import CloudKit
import CoreTransferable
import Foundation

/// What the share sheet sends. The share is created only once the person picks
/// who to send it to (Messages, Mail, AirDrop, copy link).
struct SharedPlanInvite: Transferable, @unchecked Sendable {
    let service: SharedPlanService
    let container: CKContainer
    let existingShare: CKShare?
    let plan: SpendingPlan
    let planName: String

    static var transferRepresentation: some TransferRepresentation {
        CKShareTransferRepresentation { invite in
            if let share = invite.existingShare {
                return .existing(share, container: invite.container)
            }
            return .prepareShare(container: invite.container) {
                guard await !MoneyStore.shared.isWriteBlocked else { throw CocoaError(.fileWriteUnknown) }
                let share = try await invite.service.createShare(plan: invite.plan, planName: invite.planName)
                await MoneyStore.shared.syncSharedPlan()
                return share
            }
        }
    }
}
