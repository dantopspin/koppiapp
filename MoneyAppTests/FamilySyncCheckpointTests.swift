import Foundation
import Testing
@testable import MoneyApp

private final class FamilyFailNthWrite: @unchecked Sendable {
    private let lock = NSLock()
    private let failing: Int
    private var count = 0

    init(_ failing: Int) { self.failing = failing }

    func write(_ bytes: Data, _ url: URL) throws {
        try lock.withLock {
            count += 1
            if count == failing { throw CocoaError(.fileWriteOutOfSpace) }
            try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}

@MainActor
struct FamilySyncCheckpointTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func money(_ amount: Int) -> Money { Money(minorUnits: amount, currencyCode: "USD") }
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "KoppiFamilySync-\(UUID().uuidString)")
    }

    private func returned(_ attempt: FamilyUploadAttempt, tag: UInt8 = 1) -> [FamilyServerRecord] {
        // Stand-in system fields for pure queue tests, never CKRecord data.
        attempt.items.map { FamilyServerRecord(value: $0.value, systemFields: Data([tag]),
            ledgerHead: $0.value.key == .plan ? attempt.id : nil) }
    }

    private func owner(root: URL, writer: (@Sendable (Data, URL) throws -> Void)? = nil) async throws -> (FamilySpaceScope, FamilyLedgerStorage, FamilyLedgerStorage.Opened, Payment, FamilyZoneBinding) {
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "verified-owner")
        let storage = writer.map { FamilyLedgerStorage(scope: scope, root: root, writeDocument: $0) }
            ?? FamilyLedgerStorage(scope: scope, root: root)
        let opened = try await storage.createEmpty(currencyCode: "USD", now: now, calendar: .current)
        var snapshot = opened.snapshot
        let card = Card(name: "Family Cash", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let payment = Payment(amount: money(500), category: .groceries, cardID: card.id, date: now)
        snapshot.cards = [card]
        snapshot.payments = [payment]
        let saved = try await storage.commit(snapshot, expecting: opened.revision)
        let binding = FamilyZoneBinding(spaceID: scope.spaceID, database: .ownerPrivate, ownerRecordName: "owner")
        let empty = try FamilyServerSnapshot(binding: binding, entries: [])
        let initialized = try await storage.startOwnerSync(emptyServer: empty, expecting: saved.revision)
        return (scope, storage, initialized, payment, binding)
    }

    @Test func editsDuringAnUploadRemainPendingAfterAcknowledgement() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, storage, initial, payment, binding) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let first = try #require(pending)
        #expect(first.attempt.items.count == 3)
        var changed = first.opened.snapshot
        changed.payments[0].amount = money(800)
        changed.payments[0].planAmount = money(800)
        let edited = try await storage.commit(changed, expecting: first.opened.revision)
        #expect(edited.checkpoint?.inFlight == first.attempt)
        let acked = try await storage.acknowledgeUpload(attemptID: first.attempt.id, saved: returned(first.attempt))
        #expect(acked.snapshot.payments.first?.amount == money(800))
        #expect(acked.checkpoint?.pendingCount == 1)
        #expect(acked.checkpoint?.inFlight == nil)
        #expect(acked.checkpoint?.requiresRemoteRefresh == true)
        await #expect(throws: FamilySyncQueueError.wrongAttempt) {
            try await storage.acknowledgeUpload(attemptID: first.attempt.id, saved: returned(first.attempt))
        }
        await #expect(throws: FamilySyncQueueError.remoteRefreshRequired) {
            try await storage.prepareUpload(expecting: acked.revision)
        }
        let complete = try FamilyServerSnapshot(binding: binding, entries: returned(first.attempt))
        let refreshed = try await storage.acceptRemote(complete)
        let secondOptional = try await storage.prepareUpload(expecting: refreshed.revision)
        let second = try #require(secondOptional)
        #expect(second.attempt.items.count == 2)
        #expect(second.attempt.previousLedgerHead == first.attempt.id)
        let guardedPlan = try #require(second.attempt.items.first { $0.value.key == .plan })
        #expect(guardedPlan.previousSystemFields == Data([1]))
        let edit = try #require(second.attempt.items.first { $0.value.key == .entity(.payment, payment.id) })
        #expect(edit.value.body == .payment(changed.payments[0]))
        #expect(edit.previousSystemFields == Data([1]))
    }

    @Test func lostAcknowledgementAndRestartDoNotReplayAnAcceptedVersion() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, _, binding) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let upload = try #require(pending)
        var newer = upload.opened.snapshot
        newer.payments[0].amount = money(900)
        newer.payments[0].planAmount = money(900)
        _ = try await storage.commit(newer, expecting: upload.opened.revision)
        await storage.close()

        let afterRestart = FamilyLedgerStorage(scope: scope, root: root)
        let reopened = try await afterRestart.openExisting()
        #expect(reopened.checkpoint?.inFlight == upload.attempt)
        #expect(reopened.snapshot.payments.first?.amount == money(900))
        await #expect(throws: FamilySyncQueueError.uploadInFlight) {
            try await afterRestart.prepareUpload(expecting: reopened.revision)
        }
        let acceptedButResponseLost = try FamilyServerSnapshot(binding: binding, entries: returned(upload.attempt))
        let recovered = try await afterRestart.recoverUpload(attemptID: upload.attempt.id, remote: acceptedButResponseLost)
        #expect(recovered.checkpoint?.blocked == nil)
        #expect(recovered.checkpoint?.pendingCount == 1)
        #expect(recovered.snapshot.payments.first?.amount == money(900))
        let retry = try await afterRestart.prepareUpload(expecting: recovered.revision)
        let followUp = try #require(retry)
        #expect(followUp.attempt.items.count == 2)
        #expect(followUp.attempt.previousLedgerHead == upload.attempt.id)
        #expect(followUp.attempt.items.contains { $0.value.body == .payment(newer.payments[0]) })
    }

    @Test func partialAcknowledgementNeverClearsTheFrozenAttempt() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, _, _) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let upload = try #require(pending)
        await #expect(throws: FamilySyncQueueError.incompleteAcknowledgement) {
            try await storage.acknowledgeUpload(attemptID: upload.attempt.id, saved: Array(returned(upload.attempt).prefix(1)))
        }
        await storage.close()
        let afterRestart = FamilyLedgerStorage(scope: scope, root: root)
        let reopened = try await afterRestart.openExisting()
        #expect(reopened.checkpoint?.inFlight == upload.attempt)
        #expect(reopened.checkpoint?.pendingCount == 3)
        #expect(reopened.checkpoint?.server.records.records.isEmpty == true)
    }

    @Test func authoritativeEmptyFetchAllowsRetryWithoutInventingAnAcknowledgement() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, storage, initial, _, binding) = try await owner(root: root)
        let firstPending = try await storage.prepareUpload(expecting: initial.revision)
        let first = try #require(firstPending)
        let stillEmpty = try FamilyServerSnapshot(binding: binding, entries: [])
        let recovered = try await storage.recoverUpload(attemptID: first.attempt.id, remote: stillEmpty)
        #expect(recovered.checkpoint?.pendingCount == 3)
        let secondPending = try await storage.prepareUpload(expecting: recovered.revision)
        let second = try #require(secondPending)
        #expect(second.attempt.id != first.attempt.id)
        #expect(second.attempt.items == first.attempt.items)
    }

    @Test func durableConflictBlocksTheQueueWithoutChangingLedger() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, _, binding) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let upload = try #require(pending)
        let baseline = try FamilyServerSnapshot(binding: binding, entries: returned(upload.attempt))
        let ack = try await storage.acknowledgeUpload(attemptID: upload.attempt.id, saved: returned(upload.attempt))
        var local = ack.snapshot
        local.payments[0].amount = money(700)
        local.payments[0].planAmount = money(700)
        _ = try await storage.commit(local, expecting: ack.revision)

        let remoteHead = UUID()
        let entries = returned(upload.attempt).map { entry -> FamilyServerRecord in
            if entry.value.key == .plan {
                return FamilyServerRecord(value: entry.value, systemFields: Data([2]), ledgerHead: remoteHead)
            }
            guard case .payment(var payment) = entry.value.body else { return entry }
            payment.amount = money(1_100)
            payment.planAmount = money(1_100)
            return FamilyServerRecord(value: FamilyRecord(spaceID: scope.spaceID, body: .payment(payment)), systemFields: Data([2]))
        }
        let remote = try FamilyServerSnapshot(binding: binding, entries: entries)
        let blocked = try await storage.acceptRemote(remote)
        #expect(blocked.snapshot.payments.first?.amount == money(700))
        guard case .recordConflicts(let conflicts)? = blocked.checkpoint?.blocked else {
            Issue.record("Concurrent money edits should persist conflict evidence")
            return
        }
        #expect(conflicts.count == 1)
        await #expect(throws: FamilySyncQueueError.blocked) {
            try await storage.prepareUpload(expecting: blocked.revision)
        }
        await storage.close()
        let reopenedStorage = FamilyLedgerStorage(scope: scope, root: root)
        let reopened = try await reopenedStorage.openExisting()
        #expect(reopened.checkpoint?.blocked == blocked.checkpoint?.blocked)
        #expect(reopened.checkpoint?.base == baseline.records)
        #expect(reopened.checkpoint?.server == remote)
        #expect(reopened.snapshot.payments.first?.amount == money(700))
        let key = try #require(conflicts.first?.key)
        let resolved = try await reopenedStorage.resolveReview(expecting: reopened.revision, remote: remote,
            reviewedHead: remoteHead, choices: [key: .keepLocal])
        #expect(resolved.checkpoint?.blocked == nil)
        #expect(resolved.checkpoint?.pendingCount == 1)
        #expect(resolved.snapshot.payments.first?.amount == money(700))
        #expect(resolved.checkpoint?.lastResolution?.choices[key] == .keepLocal)
    }

    @Test func failedAttemptPersistenceNeverReleasesAnUploadOrAdvancesTheCheckpoint() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FamilyFailNthWrite(4)
        let (scope, storage, initial, _, _) = try await owner(root: root, writer: { bytes, url in
            try writer.write(bytes, url)
        })
        await #expect(throws: CocoaError.self) {
            try await storage.prepareUpload(expecting: initial.revision)
        }
        await storage.close()
        let reopenedStorage = FamilyLedgerStorage(scope: scope, root: root)
        let reopened = try await reopenedStorage.openExisting()
        #expect(reopened.checkpoint?.inFlight == nil)
        #expect(reopened.checkpoint?.pendingCount == 3)
        #expect(reopened.snapshot.payments.count == 1)
    }

    @Test func capacityIncludesGuardAndRejectsBeforeDurableCommit() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, storage, initial, _, binding) = try await owner(root: root)
        let seedPending = try await storage.prepareUpload(expecting: initial.revision)
        let seed = try #require(seedPending)
        let ack = try await storage.acknowledgeUpload(attemptID: seed.attempt.id, saved: returned(seed.attempt))
        let baseline = try FamilyServerSnapshot(binding: binding, entries: returned(seed.attempt))
        let refreshed = try await storage.acceptRemote(baseline)
        #expect(ack.checkpoint?.pendingCount == 0)
        var snapshot = refreshed.snapshot
        let card = try #require(snapshot.cards.first)
        for _ in 0..<(FamilySyncCheckpoint.maxAtomicRecords - 1) {
            snapshot.payments.append(Payment(amount: money(100), category: .groceries, cardID: card.id, date: now))
        }
        let full = try await storage.commit(snapshot, expecting: refreshed.revision)
        snapshot.payments.append(Payment(amount: money(100), category: .groceries, cardID: card.id, date: now))
        await #expect(throws: FamilySyncQueueError.batchTooLarge(FamilySyncCheckpoint.maxAtomicRecords + 1)) {
            try await storage.commit(snapshot, expecting: full.revision)
        }
        let unchanged = try await storage.currentView()
        #expect(unchanged.revision == full.revision)
        #expect(unchanged.snapshot.payments == full.snapshot.payments)
        let prepared = try await storage.prepareUpload(expecting: full.revision)
        let attempt = try #require(prepared)
        #expect(attempt.attempt.items.count == FamilySyncCheckpoint.maxAtomicRecords)
        #expect(attempt.attempt.items.contains { $0.value.key == .plan })
    }

    @Test func participantBootstrapDoesNotQueueABlankPlan() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, ownerStorage, initial, _, ownerBinding) = try await owner(root: root)
        let pending = try await ownerStorage.prepareUpload(expecting: initial.revision)
        let upload = try #require(pending)
        let participant = try FamilySpaceScope(spaceID: scope.spaceID, accountIdentifier: "verified-participant")
        let storage = FamilyLedgerStorage(scope: participant, root: root)
        let participantBinding = FamilyZoneBinding(spaceID: scope.spaceID, database: .participantShared, ownerRecordName: ownerBinding.ownerRecordName)
        let remote = try FamilyServerSnapshot(binding: participantBinding, entries: returned(upload.attempt))
        let joined = try await storage.createJoined(remote: remote)
        #expect(joined.snapshot.payments.count == 1)
        #expect(joined.checkpoint?.pendingCount == 0)
        #expect(joined.checkpoint?.binding.database == .participantShared)
        let noUpload = try await storage.prepareUpload(expecting: joined.revision)
        #expect(noUpload == nil)
    }
    @Test func ownerRestoreUsesRemoteBaseWithoutPendingUploads() async throws {
        let originalRoot = folder()
        let newDeviceRoot = folder()
        defer {
            try? FileManager.default.removeItem(at: originalRoot)
            try? FileManager.default.removeItem(at: newDeviceRoot)
        }
        let (scope, storage, initial, payment, binding) = try await owner(root: originalRoot)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let upload = try #require(pending)
        let remote = try FamilyServerSnapshot(binding: binding, entries: returned(upload.attempt))
        let restored = FamilyLedgerStorage(scope: scope, root: newDeviceRoot)
        let view = try await restored.createRestoredOwner(remote: remote)
        #expect(view.snapshot.payments.first?.id == payment.id)
        #expect(view.checkpoint?.pendingCount == 0)
        #expect(view.checkpoint?.base == remote.records)
        #expect(try await restored.prepareUpload(expecting: view.revision) == nil)
    }

    private enum SimulatedCAS: Error, Equatable { case staleHead }
    /// Models one atomic server change-tag check, NOT a CloudKit integration
    /// test. Native two-device tests must confirm CKSyncEngine sends the
    /// guard and other records atomically with stale-tag rejection.
    private func simulatedApply(_ attempt: FamilyUploadAttempt,
                                to server: FamilyServerSnapshot, tag: UInt8) throws -> FamilyServerSnapshot {
        try attempt.validateGuard()
        guard attempt.binding == server.binding,
              attempt.previousLedgerHead == server.ledgerHead,
              attempt.items.allSatisfy({ server.systemFields[$0.value.key] == $0.previousSystemFields }) else {
            throw SimulatedCAS.staleHead
        }
        return try server.addingAcknowledged(returned(attempt, tag: tag))
    }

    @Test func independentDeviceWritesShareGuardAndDuplicateBillRequiresReview() async throws {
        let root = folder(), secondRoot = folder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        let (scope, first, initial, _, binding) = try await owner(root: root)
        // The bill is already marked paid but not linked to a payment. Two
        // clients independently link different payment IDs to this occurrence;
        // the only shared changed record in their batches is the plan guard.
        let bill = Bill(name: "Rent", amount: money(10_000), dueDate: now, paidOn: now)
        var withBill = initial.snapshot
        withBill.bills = [bill]
        let staged = try await first.commit(withBill, expecting: initial.revision)
        let seedPending = try await first.prepareUpload(expecting: staged.revision)
        let seed = try #require(seedPending)
        let empty = try FamilyServerSnapshot(binding: binding, entries: [])
        let baseline = try simulatedApply(seed.attempt, to: empty, tag: 1)
        _ = try await first.acknowledgeUpload(attemptID: seed.attempt.id, saved: returned(seed.attempt))
        let a = try await first.acceptRemote(baseline)
        let second = FamilyLedgerStorage(scope: scope, root: secondRoot)
        let b = try await second.createRestoredOwner(remote: baseline)
        let card = try #require(a.snapshot.cards.first)
        let p1 = Payment(amount: money(10_000), category: .groceries, cardID: card.id, date: now, billID: bill.id)
        let p2 = Payment(amount: money(10_000), category: .groceries, cardID: card.id, date: now, billID: bill.id)
        var left = a.snapshot, right = b.snapshot
        left.payments.append(p1)
        right.payments.append(p2)
        let leftEdit = try await first.commit(left, expecting: a.revision)
        let rightEdit = try await second.commit(right, expecting: b.revision)
        let leftPending = try await first.prepareUpload(expecting: leftEdit.revision)
        let rightPending = try await second.prepareUpload(expecting: rightEdit.revision)
        let one = try #require(leftPending), two = try #require(rightPending)
        #expect(one.attempt.previousLedgerHead == two.attempt.previousLedgerHead)
        #expect(Set(one.attempt.items.map { $0.value.key }).intersection(two.attempt.items.map { $0.value.key }) == [.plan])
        let landed = try simulatedApply(one.attempt, to: baseline, tag: 2)
        #expect(landed.ledgerHead == one.attempt.id)
        #expect(try FamilyRecordCodec.snapshot(from: landed.records).payments.filter { $0.billID == bill.id }.count == 1)
        #expect(throws: SimulatedCAS.staleHead) {
            try simulatedApply(two.attempt, to: landed, tag: 3)
        }
        let blocked = try await second.recoverUpload(attemptID: two.attempt.id, remote: landed)
        #expect(blocked.checkpoint?.blocked == .invalidCandidate(.duplicateBillPayment))
        #expect(blocked.snapshot.payments.contains(p2))
        #expect(!blocked.snapshot.payments.contains(p1))
        // An explicit discard is a tombstone, not an absent or silently
        // overwritten pending payment. It retains the original decision data.
        let head = try #require(landed.ledgerHead)
        let localKey = FamilyRecordKey.entity(.payment, p2.id)
        await #expect(throws: FamilySyncQueueError.staleReview) {
            try await second.resolveReview(expecting: blocked.revision, remote: landed,
                reviewedHead: UUID(), choices: [localKey: .tombstone])
        }
        await #expect(throws: FamilySyncQueueError.invalidResolution) {
            try await second.resolveReview(expecting: blocked.revision, remote: landed,
                reviewedHead: head, choices: [localKey: .keepRemote])
        }
        let repaired = try await second.resolveReview(expecting: blocked.revision, remote: landed,
            reviewedHead: head, choices: [localKey: .tombstone])
        #expect(repaired.checkpoint?.blocked == nil)
        #expect(repaired.snapshot.payments.contains(p1))
        #expect(!repaired.snapshot.payments.contains(p2))
        #expect(repaired.snapshot.deletedPaymentIDs.contains(p2.id))
        #expect(repaired.checkpoint?.lastResolution?.choices[localKey] == .tombstone)
        #expect(repaired.checkpoint?.lastResolution?.originalEvidence.first?.local == .live(.payment(p2)))
        await second.close()
        let reopened = FamilyLedgerStorage(scope: scope, root: secondRoot)
        let recovered = try await reopened.openExisting()
        #expect(recovered.checkpoint?.lastResolution == repaired.checkpoint?.lastResolution)
        #expect(recovered.snapshot.deletedPaymentIDs.contains(p2.id))
    }

    @Test func exactHeadRequiredForAcknowledgementAndUnchangedHeadCannotHideRemoteEdit() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, _, binding) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let attempt = try #require(pending)
        let forged = returned(attempt.attempt).map { entry in
            FamilyServerRecord(value: entry.value, systemFields: entry.systemFields,
                ledgerHead: entry.value.key == .plan ? UUID() : nil)
        }
        await #expect(throws: FamilySyncQueueError.incompleteAcknowledgement) {
            try await storage.acknowledgeUpload(attemptID: attempt.attempt.id, saved: forged)
        }
        #expect(try await storage.currentView().checkpoint?.inFlight == attempt.attempt)
        let confirmed = try await storage.acknowledgeUpload(attemptID: attempt.attempt.id, saved: returned(attempt.attempt))
        let changed = returned(attempt.attempt).map { entry -> FamilyServerRecord in
            guard case .payment(var payment) = entry.value.body else { return entry }
            payment.amount = money(999)
            payment.planAmount = money(999)
            return FamilyServerRecord(value: FamilyRecord(spaceID: scope.spaceID, body: .payment(payment)), systemFields: Data([2]))
        }
        let invalidRemote = try FamilyServerSnapshot(binding: binding, entries: changed)
        await #expect(throws: FamilySyncQueueError.unguardedRemoteChange) {
            try await storage.acceptRemote(invalidRemote)
        }
        let current = try await storage.currentView()
        #expect(current.revision == confirmed.revision)
        #expect(current.snapshot.payments == confirmed.snapshot.payments)
    }

    @Test func aggregateAndIndividualPayloadBudgetRejectBeforeSend() throws {
        let id = UUID()
        let card = Card(name: "Family Cash", currencyCode: "USD", tint: .violet, openingBalance: 5000)
        func item(bytes: Int) -> FamilyUploadItem {
            var payment = Payment(amount: money(100), category: .groceries, cardID: card.id, date: now)
            payment.note = String(repeating: "x", count: bytes)
            return FamilyUploadItem(value: FamilyRecord(spaceID: id, body: .payment(payment)), previousSystemFields: nil)
        }
        #expect(throws: FamilySyncQueueError.recordTooLarge) {
            try FamilyBatchBudget.validate([item(bytes: FamilyBatchBudget.maxRecordPayloadBytes)])
        }
        #expect(throws: FamilySyncQueueError.batchBytesTooLarge) {
            try FamilyBatchBudget.validate((0..<3).map { _ in item(bytes: 400_000) })
        }
    }


    @Test func reviewedRemoteEditCannotResurrectLocalTombstone() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, payment, binding) = try await owner(root: root)
        let pending = try await storage.prepareUpload(expecting: initial.revision)
        let seed = try #require(pending)
        let ack = try await storage.acknowledgeUpload(attemptID: seed.attempt.id, saved: returned(seed.attempt))
        var deleted = ack.snapshot
        deleted.payments.removeAll { $0.id == payment.id }
        deleted.deletedPaymentIDs.append(payment.id)
        _ = try await storage.commit(deleted, expecting: ack.revision)
        let head = UUID()
        let remoteEntries = returned(seed.attempt).map { entry -> FamilyServerRecord in
            if entry.value.key == .plan {
                return FamilyServerRecord(value: entry.value, systemFields: Data([2]), ledgerHead: head)
            }
            guard case .payment(var edited) = entry.value.body else { return entry }
            edited.amount = money(1200)
            edited.planAmount = money(1200)
            return FamilyServerRecord(value: FamilyRecord(spaceID: scope.spaceID, body: .payment(edited)), systemFields: Data([2]))
        }
        let remote = try FamilyServerSnapshot(binding: binding, entries: remoteEntries)
        let blocked = try await storage.acceptRemote(remote)
        let key = FamilyRecordKey.entity(.payment, payment.id)
        await #expect(throws: FamilyRecordError.inconsistentDeletion) {
            try await storage.resolveReview(expecting: blocked.revision, remote: remote,
                reviewedHead: head, choices: [key: .keepRemote])
        }
        let resolved = try await storage.resolveReview(expecting: blocked.revision, remote: remote,
            reviewedHead: head, choices: [key: .keepLocal])
        #expect(resolved.snapshot.payments.isEmpty)
        #expect(resolved.snapshot.deletedPaymentIDs == [payment.id])
        #expect(resolved.checkpoint?.blocked == nil)
    }

    @Test func resolveReviewAtCapacityHeadroomDoesNotDeadlockWithBatchTooLarge() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (scope, storage, initial, _, binding) = try await owner(root: root)
        let bill = Bill(name: "Rent", amount: money(10_000), dueDate: now, paidOn: now)
        var withBill = initial.snapshot
        withBill.bills = [bill]
        let staged = try await storage.commit(withBill, expecting: initial.revision)
        let seedPending = try await storage.prepareUpload(expecting: staged.revision)
        let seed = try #require(seedPending)
        let seedSaved = returned(seed.attempt)
        let ack = try await storage.acknowledgeUpload(attemptID: seed.attempt.id, saved: seedSaved)
        let baseline = try FamilyServerSnapshot(binding: binding, entries: seedSaved)
        let refreshed = try await storage.acceptRemote(baseline)
        #expect(ack.checkpoint?.pendingCount == 0)

        // Stage 99 pending local payments (98 ordinary + 1 settling `bill`) = 100 total with plan guard.
        var localSnapshot = refreshed.snapshot
        let card = try #require(localSnapshot.cards.first)
        for _ in 0..<(FamilySyncCheckpoint.maxAtomicRecords - 2) {
            localSnapshot.payments.append(Payment(amount: money(100), category: .groceries, cardID: card.id, date: now))
        }
        let localSettlement = Payment(amount: money(10_000), category: .bills, cardID: card.id, date: now, billID: bill.id)
        localSnapshot.payments.append(localSettlement)
        let full = try await storage.commit(localSnapshot, expecting: refreshed.revision)
        #expect(full.checkpoint?.pendingCount == FamilySyncCheckpoint.maxAtomicRecords - 1)

        // Concurrent remote device independently settles the same bill.
        let remoteHead = UUID()
        let remoteSettlement = Payment(amount: money(10_000), category: .bills, cardID: card.id, date: now, billID: bill.id)
        var remoteEntries = seedSaved.map { entry -> FamilyServerRecord in
            if entry.value.key == .plan {
                return FamilyServerRecord(value: entry.value, systemFields: Data([2]), ledgerHead: remoteHead)
            }
            return entry
        }
        remoteEntries.append(FamilyServerRecord(
            value: FamilyRecord(spaceID: scope.spaceID, body: .payment(remoteSettlement)),
            systemFields: Data([2])
        ))
        let remote = try FamilyServerSnapshot(binding: binding, entries: remoteEntries)
        let blocked = try await storage.acceptRemote(remote)
        #expect(blocked.checkpoint?.blocked == .invalidCandidate(.duplicateBillPayment))

        // Resolving by keeping local settlement and tombstoning remote duplicate produces 101 records
        // (99 local payments + 1 remote tombstone + 1 plan guard) and must succeed without batchTooLarge(101).
        let remoteKey = FamilyRecordKey.entity(.payment, remoteSettlement.id)
        let resolved = try await storage.resolveReview(
            expecting: blocked.revision,
            remote: remote,
            reviewedHead: remoteHead,
            choices: [remoteKey: .tombstone]
        )
        #expect(resolved.checkpoint?.blocked == nil)
        #expect(resolved.snapshot.payments.contains(localSettlement))
        #expect(resolved.snapshot.deletedPaymentIDs.contains(remoteSettlement.id))

        let prepared = try await storage.prepareUpload(expecting: resolved.revision)
        let attempt = try #require(prepared)
        #expect(attempt.attempt.items.count == FamilySyncCheckpoint.maxAtomicRecords + 1)
        await storage.close()

        let reopened = FamilyLedgerStorage(scope: scope, root: root)
        let recovered = try await reopened.openExisting()
        #expect(recovered.checkpoint?.inFlight == attempt.attempt)
    }

}
