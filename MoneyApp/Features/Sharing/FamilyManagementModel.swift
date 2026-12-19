@preconcurrency import CloudKit
import Foundation
import Observation

/// Root-owned, explicitly opted-in management adapter. It never holds a
/// financial snapshot, routes Personal mutations, or starts a second session.
/// The destination creates this after AppLock/setup and passes the SAME
/// session, driver and app-owned PurchaseManager.
@MainActor @Observable
final class FamilyManagementModel {
    enum Kind: Equatable { case owner, joined, archive }
    struct Space: Identifiable, Equatable {
        let binding: FamilyZoneBinding
        let kind: Kind
        var id: UUID { binding.spaceID }
    }
    struct Recovery: Identifiable {
        let id: UUID
        let phase: FamilyOwnerProvisioning.Phase
        let binding: FamilyZoneBinding?
    }
    struct Sheet: Identifiable {
        let ticket: FamilyCloudSession.SystemSharingTicket
        var id: UUID { ticket.reservation.id }
    }
    enum Feedback: Equatable {
        case none, retry, shareUpdateFailed, setupIncomplete
    }

    let purchases: PurchaseManager
    let inbox: FamilyInvitationInbox
    @ObservationIgnored private let session: FamilyCloudSession
    @ObservationIgnored private let driver: FamilyAutomaticSync
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var terminated = false
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var reservation: FamilyCloudSession.SystemSharingReservation?
    @ObservationIgnored private var nativeFailed = false

    private(set) var available = false
    private(set) var busy = false
    private(set) var discoveryComplete = false
    private(set) var spaces: [Space] = []
    private(set) var unfinished: [Recovery] = []
    private(set) var feedback: Feedback = .none
    private(set) var sheet: Sheet?

    var canCreate: Bool {
        available && discoveryComplete && !busy && reservation == nil &&
        purchases.hasVerifiedFamilyAccessNow && unfinished.isEmpty &&
        !spaces.contains { $0.kind == .owner }
    }
    var canJoin: Bool {
        available && !busy && reservation == nil && purchases.hasVerifiedFamilyAccessNow
    }
    var canInteract: Bool { available && !busy && reservation == nil }
    var canManage: Bool { canInteract && purchases.hasVerifiedFamilyAccessNow }
    var showsFamilyPlanPrompt: Bool { available && purchases.familyEntitlement == .notEntitled }
    var showsOwnerStopFallback: Bool { !canManage && purchases.familyEntitlement == .notEntitled }

    init(session: FamilyCloudSession, driver: FamilyAutomaticSync,
         purchases: PurchaseManager, inbox: FamilyInvitationInbox = .shared) {
        self.session = session
        self.driver = driver
        self.purchases = purchases
        self.inbox = inbox
    }

    /// Root, not the settings screen, owns activation. No startup before
    /// opt-in, onboarding, unlock and account-pinned session construction.
    func activate() async {
        guard !available, !terminated else { return }
        available = true
        await refresh()
    }

    /// Terminal for this account session. Root must construct a new session
    /// and model following lock/logout or account switch. Invalidate UI
    /// synchronously before the async close or any delayed response arrives.
    @discardableResult
    func invalidate(accountChanged: Bool = false) -> Task<Void, Never> {
        if accountChanged { inbox.clear() }
        if let closeTask { return closeTask }
        generation = UUID()
        terminated = true
        available = false
        discoveryComplete = false
        spaces = []
        unfinished = []
        sheet = nil
        reservation = nil
        busy = false
        feedback = .none
        nativeFailed = false
        let driver = self.driver
        let task = Task { await driver.accountChanged() }
        closeTask = task
        return task
    }

    private func current(_ token: UUID) -> Bool {
        available && generation == token && !Task.isCancelled
    }

    /// Single-consumer sync loop owned by the app root forwards events here.
    /// A stale/revoked space must cease to be selectable; the root must also
    /// clear any financial presentation it owns. No snapshot in this model.
    func receive(_ event: FamilyAutomaticSync.Event) {
        switch event.status {
        case .accountClosed:
            if available { invalidate(accountChanged: true) } else { inbox.clear() }
        case .revoked, .reauthorizationRequired:
            if let binding = event.binding {
                spaces.removeAll { $0.binding == binding }
            } else { spaces = [] }
            discoveryComplete = false
            feedback = .retry
            // Invalidate any currently executing discovery/presentation
            // result rather than permitting it to republish stale state.
            generation = UUID()
            busy = false
            if sheet != nil { sheet = nil }
            reservation = nil
        default: break
        }
    }

    func refresh() async {
        guard canInteract else { return }
        let token = generation
        busy = true
        discoveryComplete = false
        spaces = []
        unfinished = []
        feedback = .none
        defer { if generation == token { busy = false } }
        do {
            let owned = try await session.discoverOwnedSpaces()
            guard current(token) else { return }
            let intents = try await session.ownerProvisioningIntents()
            guard current(token) else { return }
            // Interrupted creation/stop is explicit recovery, never a
            // silent second empty creation or automatic financial mutation.
            let recovery = intents.filter { intent in
                intent.phase == .preparing || intent.phase == .stopping ||
                (intent.phase == .ready && !owned.contains { $0.binding.spaceID == intent.spaceID })
            }
            var discovered: [Space] = []
            for space in owned {
                if recovery.contains(where: { $0.spaceID == space.binding.spaceID }) { continue }
                _ = try await session.restoreOwned(binding: space.binding, archive: !space.shared)
                guard current(token) else { return }
                discovered.append(Space(binding: space.binding, kind: space.shared ? .owner : .archive))
            }
            let joined = try await session.discoverJoinedBindings()
            guard current(token) else { return }
            for binding in joined {
                _ = try await session.bootstrapParticipant(binding: binding)
                guard current(token) else { return }
                discovered.append(Space(binding: binding, kind: .joined))
            }
            // Reject duplicate identifiers rather than render ambiguous rows.
            guard Set(discovered.map(\.id)).count == discovered.count else {
                throw FamilyCloudTransportError.wrongDatabase
            }
            spaces = discovered
            unfinished = recovery.map { intent in
                Recovery(id: intent.spaceID, phase: intent.phase,
                    binding: owned.first { $0.binding.spaceID == intent.spaceID }?.binding)
            }
            discoveryComplete = true
            if !recovery.isEmpty { feedback = .setupIncomplete }
        } catch {
            guard current(token) else { return }
            feedback = .retry
        }
    }

    /// currency comes from the root's explicit Family setup choice. The
    /// service creates a new empty ledger; nothing in Personal is copied.
    func create(currencyCode: String, calendar: Calendar) async {
        guard canCreate else { return }
        await mutate {
            _ = try await self.session.createOwner(currencyCode: currencyCode, now: .now, calendar: calendar)
        }
    }

    func accept(invitationID: UUID) async {
        guard canJoin,
              let invitation = inbox.pending.first(where: { $0.id == invitationID }),
              let metadata = invitation.metadata else { return }
        let token = generation
        await mutate {
            _ = try await self.session.inspectInvitation(metadata)
            guard self.current(token), self.purchases.hasVerifiedFamilyAccessNow else {
                throw FamilyPurchaseAccessError.subscriptionRequired
            }
            _ = try await self.session.acceptInvitation(metadata)
            guard self.current(token) else { return }
            self.inbox.remove(invitationID)
        }
    }

    func resume(_ recovery: Recovery) async {
        guard canInteract, unfinished.contains(where: { $0.id == recovery.id && $0.phase == recovery.phase }) else { return }
        switch recovery.phase {
        case .preparing:
            guard purchases.hasVerifiedFamilyAccessNow else { return }
            await mutate { _ = try await self.session.resumeOwner(spaceID: recovery.id) }
        case .stopping:
            guard let binding = recovery.binding else { return }
            await mutate { try await self.session.stopSharing(binding: binding) }
        default: break
        }
    }

    func leave(_ space: Space) async {
        guard canInteract, space.kind == .joined, spaces.contains(space) else { return }
        await mutate { try await self.session.leaveFamily(binding: space.binding) }
    }

    func stop(_ space: Space) async {
        guard canInteract, space.kind == .owner, spaces.contains(space) else { return }
        await mutate { try await self.session.stopSharing(binding: space.binding) }
    }

    /// Called by a deliberate user action only. A pending checkpoint or
    /// blocked upload prevents presentation inside the session itself.
    func manage(_ space: Space) async {
        guard canManage, space.kind == .owner, spaces.contains(space) else { return }
        let token = generation
        busy = true
        feedback = .none
        defer { if generation == token { busy = false } }
        do {
            let ticket = try await session.beginSystemSharing(binding: space.binding)
            guard current(token), purchases.hasVerifiedFamilyAccessNow else {
                // No controller was presented. Release the fence only after
                // verified reconciliation, not by tapping a stale sheet.
                _ = try? await session.finishSystemSharing(ticket.reservation)
                return
            }
            reservation = ticket.reservation
            nativeFailed = false
            sheet = Sheet(ticket: ticket)
        } catch {
            guard current(token) else { return }
            feedback = .retry
        }
    }

    func nativeEvent(_ event: FamilyNativeSharingController.Event, ticketID: UUID) {
        guard available, reservation?.id == ticketID else { return }
        switch event {
        case .saved:
            // Apple may still be presenting an invitation sub-sheet.
            // Wait for dismissal, then fetch authoritative server truth.
            discoveryComplete = false
        case .stopped:
            discoveryComplete = false
            sheet = nil
        case .failed:
            nativeFailed = true
            discoveryComplete = false
            sheet = nil
        }
    }

    func dismissShare() { sheet = nil }

    /// SwiftUI onDismiss calls this once. Duplicate callbacks are harmless;
    /// callbacks from a stale controller cannot transition another space.
    func reconcileDismissedShare() async {
        guard let pending = reservation, sheet == nil else { return }
        let token = generation
        busy = true
        discoveryComplete = false
        reservation = nil
        let failed = nativeFailed
        nativeFailed = false
        do {
            let result = try await session.finishSystemSharing(pending)
            guard current(token) else {
                if generation == token { busy = false; feedback = .retry }
                return
            }
            // Update the one verified space immediately; avoid fetching its
            // complete ledger again just because the native sheet closed.
            spaces.removeAll { $0.binding == result.binding }
            spaces.append(Space(binding: result.binding, kind: result.archived ? .archive : .owner))
            busy = false
            if failed { feedback = .shareUpdateFailed }
            await driver.request(.manual)
        } catch {
            guard generation == token, available else { return }
            busy = false
            spaces.removeAll { $0.binding == pending.binding }
            feedback = .retry
        }
    }

    /// A payment lapse leaves owner archive/leave/stop usable, but withdraws
    /// the ongoing native management presentation. Reconcile on dismissal.
    func entitlementChanged() {
        if !purchases.hasVerifiedFamilyAccessNow { sheet = nil }
        else if available { Task { await driver.request(.manual) } }
    }

    private func mutate(_ work: @MainActor () async throws -> Void) async {
        let token = generation
        busy = true
        discoveryComplete = false
        feedback = .none
        do {
            try await work()
            guard current(token) else { return }
            busy = false
            await refresh()
            guard current(token) else { return }
            await driver.request(.manual)
        } catch {
            guard generation == token, available else { return }
            spaces = []
            busy = false
            feedback = .retry
        }
    }
}
