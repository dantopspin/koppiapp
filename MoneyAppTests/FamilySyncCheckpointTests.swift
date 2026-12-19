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
        attempt.items.map { FamilyServerRecord(value: $0.value, systemFields: Data([tag])) }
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
        #expect(second.attempt.items.count == 1)
        #expect(second.attempt.items[0].value.key == .entity(.payment, payment.id))
        #expect(second.attempt.items[0].value.body == .payment(changed.payments[0]))
        #expect(second.attempt.items[0].previousSystemFields == Data([1]))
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
        #expect(followUp.attempt.items.count == 1)
        #expect(followUp.attempt.items[0].value.body == .payment(newer.payments[0]))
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

        let entries = returned(upload.attempt).map { entry -> FamilyServerRecord in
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

    @Test func oversizedBatchIsNotPartiallyPrepared() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, storage, initial, _, _) = try await owner(root: root)
        var snapshot = initial.snapshot
        let card = try #require(snapshot.cards.first)
        for _ in 0..<FamilySyncCheckpoint.maxAtomicRecords {
            snapshot.payments.append(Payment(amount: money(100), category: .groceries, cardID: card.id, date: now))
        }
        let updated = try await storage.commit(snapshot, expecting: initial.revision)
        await #expect(throws: FamilySyncQueueError.batchTooLarge(FamilySyncCheckpoint.maxAtomicRecords + 3)) {
            try await storage.prepareUpload(expecting: updated.revision)
        }
        let reopened = try await storage.openExisting()
        #expect(reopened.checkpoint?.inFlight == nil)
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

}
