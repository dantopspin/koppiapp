@preconcurrency import CloudKit
import Foundation

extension MoneyStore {
    /// Upload this phone's changes, then bring in everyone else's.
    /// Safe to call often: overlapping calls are dropped and nothing is sent when nothing changed.
    func syncSharedPlan() async {
        guard SharedPlanService.isFeatureEnabled, !isWriteBlocked, supportsLegacySync, sharing.isActive, sharing.beginSync() else { return }
        var runsAgain = true
        while runsAgain {
            runsAgain = await syncOnce() && SharedPlanService.isFeatureEnabled && !isWriteBlocked && supportsLegacySync && sharing.isActive && sharing.beginSync()
        }
    }

    /// One pass. True when changes arrived during it and another is needed.
    func syncOnce() async -> Bool {
        guard supportsLegacySync, !isWriteBlocked else { return sharing.endSync(error: CocoaError(.fileWriteUnknown)) }
        let generation = ledgerGeneration
        var failure: (any Error)?
        do {
            try await commitInBackground()
            guard supportsLegacySync, generation == ledgerGeneration else { throw CocoaError(.fileWriteUnknown) }
            // The upload sends everything up to here.
            hasUnsyncedWrite = false
            try await sharing.upload(payments: payments, plan: plan)
            let changes = try await sharing.download()
            guard supportsLegacySync, generation == ledgerGeneration else { throw CocoaError(.fileWriteUnknown) }
            if !changes.isEmpty {
                applyShared(changes)
                // This write replaces any queued since the upload, and with it that
                // change's own request to sync. Ask for another pass instead.
                let missedUpload = hasUnsyncedWrite
                try await commitInBackground()
                if missedUpload { _ = sharing.beginSync() }
            }
            try sharing.acknowledge(changes)
        } catch {
            failure = error
            if !sharing.isActive { removeSharedPayments() }
        }
        return sharing.endSync(error: failure)
    }

    func acceptShare(_ metadata: CKShare.Metadata) async {
        await acceptShare(ownerName: metadata.ownerIdentity.nameComponents?.formatted()) {
            try await self.sharing.accept(metadata)
        }
    }

    /// The boundary is testable without an actual iCloud invitation.
    func acceptShare(ownerName: String?, accept: () async throws -> Void) async {
        guard !isWriteBlocked, supportsLegacySync else { return }
        let generation = ledgerGeneration
        do {
            try await accept()
            guard generation == ledgerGeneration, supportsLegacySync else { return }
            await syncSharedPlan()
            guard !isWriteBlocked else { return }
            sharedWelcome = SharedPlanWelcome(ownerName: ownerName)
        } catch {
            sharing.report(error)
        }
    }

    func stopSharing() async {
        await stopSharing { try await self.sharing.stop() }
    }

    /// `stopSharing()` with the stop passed in, for tests. Other people's payments go
    /// only when this plan really ended: not when iCloud refused, and not when the
    /// answer came back after a new plan began (they'd be the new plan's).
    func stopSharing(_ stop: () async throws -> Bool) async {
        do {
            if try await stop() { removeSharedPayments() }
        } catch {
            sharing.report(error)
        }
    }

    /// Payments other people added, counted toward the shared plan.
    var sharedPaymentCount: Int {
        payments.count { $0.addedBy != nil }
    }

    /// Takes what fits this plan and leaves out what can't be counted in it. One
    /// record that doesn't fit must not hold back every one after it.
    func applyShared(_ changes: SharedPlanService.Changes) {
        guard !isWriteBlocked, supportsLegacySync, !changes.isEmpty else { return }
        for payment in changes.upserts {
            // A move is private, and a shared record never replaces your own.
            guard payment.kind != .move, !deletedPaymentIDs.contains(payment.id),
                  !payments.contains(where: { $0.id == payment.id && $0.addedBy == nil }) else { continue }
            guard payment.planAmount.currencyCode == currencyCode else {
                // An earlier version of it is no longer true either.
                payments.removeAll { $0.id == payment.id }
                post(.sharedCurrencyMismatch(shared: payment.planAmount.currencyCode, mine: currencyCode))
                continue
            }
            if let index = payments.firstIndex(where: { $0.id == payment.id }) {
                payments[index] = payment
            } else {
                payments.append(payment)
            }
        }
        let deleted = Set(changes.deletions)
        payments.removeAll { $0.addedBy != nil && deleted.contains($0.id) }
        if changes.isEverything {
            let present = Set(changes.upserts.map(\.id))
            payments.removeAll { $0.addedBy != nil && !present.contains($0.id) }
        }
        if let shared = changes.plan {
            if shared.currencyCode == plan.currencyCode {
                plan.limit = shared.limit
                plan.start = shared.start
                plan.end = shared.end
                plan.rhythm = shared.rhythm ?? plan.rhythm
                plan.monthlyAnchorDay = shared.monthlyAnchorDay
                // A participant's limit is the owner's, not derived from this
                // phone's cards, so it must not be recomputed on the next save.
                plan.cycleOpeningCash = nil
                // A smaller plan can't have more put aside than it has free.
                let setAside = min(plan.setAside ?? 0, maxSetAside)
                plan.setAside = setAside == 0 ? nil : setAside
            } else {
                // Taking the owner's limit would reinterpret every amount already
                // saved here as if it had been in their currency all along.
                post(.sharedCurrencyMismatch(shared: shared.currencyCode, mine: plan.currencyCode))
            }
        }
    }

    private func removeSharedPayments() {
        guard supportsLegacySync, sharedPaymentCount > 0 else { return }
        payments.removeAll { $0.addedBy != nil }
        // Nothing here is ours to send.
        persist(syncShared: false)
    }
}
