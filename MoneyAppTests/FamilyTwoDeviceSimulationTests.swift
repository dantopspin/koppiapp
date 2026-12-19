@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

// MARK: - In-Memory CloudKit Zone Simulator

private actor FakeCloudZoneServer {
    private var records: [FamilyRecordKey: FamilyServerRecord] = [:]
    private var nextTag: UInt64 = 1
    private var accessByAccount: [String: FamilyCloudSession.Access] = [:]
    private var revokedAccounts: Set<String> = []
    private var dropNextAckAccounts: Set<String> = []
    private var nextSendErrorByAccount: [String: FamilyCloudTransportError] = [:]
    private var reverseNextFetch = false
    private(set) var commitCount = 0

    func setAccess(_ access: FamilyCloudSession.Access, for account: String) {
        revokedAccounts.remove(account)
        accessByAccount[account] = access
    }

    func revoke(_ account: String) {
        revokedAccounts.insert(account)
        accessByAccount.removeValue(forKey: account)
    }

    func dropNextAck(for account: String) {
        dropNextAckAccounts.insert(account)
    }

    func injectNextSendError(_ error: FamilyCloudTransportError, for account: String) {
        nextSendErrorByAccount[account] = error
    }

    func setReverseNextFetch(_ enabled: Bool) {
        reverseNextFetch = enabled
    }

    func authorize(account: String) throws -> FamilyCloudSession.Access {
        if revokedAccounts.contains(account) {
            throw FamilyCloudTransportError.membershipRevoked
        }
        guard let access = accessByAccount[account] else {
            throw FamilyCloudTransportError.accessDenied
        }
        return access
    }

    func readZone(binding: FamilyZoneBinding) throws -> FamilyServerSnapshot {
        var entries = Array(records.values)
        if reverseNextFetch {
            reverseNextFetch = false
            entries = entries.sorted { $0.value.key.recordName > $1.value.key.recordName }
        }
        return try FamilyServerSnapshot(binding: binding, entries: entries)
    }

    /// Enforces per-record change-tag optimistic concurrency and `atomicByZone = true`.
    func send(_ attempt: FamilyUploadAttempt, account: String) throws -> [FamilyServerRecord] {
        if let injected = nextSendErrorByAccount.removeValue(forKey: account) {
            throw injected
        }
        if revokedAccounts.contains(account) {
            throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.permissionFailure.rawValue, retryAfter: nil)
        }
        guard let access = accessByAccount[account], access.canWrite else {
            throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.permissionFailure.rawValue, retryAfter: nil)
        }

        // Phase 1: Validate every record's previous change tag atomically before any mutation.
        for item in attempt.items {
            let existing = records[item.value.key]
            if let existing {
                guard item.previousSystemFields == existing.systemFields else {
                    throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
                }
            } else {
                guard item.previousSystemFields == nil else {
                    throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
                }
            }
        }

        // Phase 2: All checks passed; commit the entire zone batch atomically.
        var saved: [FamilyServerRecord] = []
        for item in attempt.items {
            let tag = encodeTag(nextTag)
            nextTag += 1
            let entry = FamilyServerRecord(
                value: item.value,
                systemFields: tag,
                ledgerHead: item.value.key == .plan ? attempt.id : nil
            )
            records[item.value.key] = entry
            saved.append(entry)
        }
        commitCount += 1

        // Optional fault injection: server committed, but network response to client was dropped.
        if dropNextAckAccounts.remove(account) != nil {
            throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.networkFailure.rawValue, retryAfter: nil)
        }
        return saved
    }

    private func encodeTag(_ value: UInt64) -> Data {
        var bigEndian = value.bigEndian
        return Data(bytes: &bigEndian, count: MemoryLayout<UInt64>.size)
    }
}

private actor SimulatedEngineTransport: FamilyCloudEngineTransport {
    private let server: FakeCloudZoneServer
    private let account: String
    private var invalidated = false
    private(set) var sendCount = 0

    init(server: FakeCloudZoneServer, account: String) {
        self.server = server
        self.account = account
    }

    func isInvalidated() async -> Bool { invalidated }

    func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord] {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        sendCount += 1
        return try await server.send(attempt, account: account)
    }

    func persistAfterFinancialCommit() async throws {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
    }

    func close() async {
        invalidated = true
    }
}

// MARK: - Two-Device Fixture

private enum TwoDeviceFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let calendar = Calendar(identifier: .gregorian)
    static let containerID = "iCloud.com.dantopspin.moneyapp.sim"
    static let ownerAccount = "device-a-owner"
    static let participantAccount = "device-b-participant"

    static func tempRoot(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "koppi-sim-\(tag)-\(UUID().uuidString)")
    }

    static func makeSession(
        account: String,
        root: URL,
        server: FakeCloudZoneServer,
        engine: SimulatedEngineTransport
    ) -> FamilyCloudSession {
        let hooks = FamilyCloudSessionTransportHooks(
            containerID: containerID,
            userRecordName: { account },
            authorizeShare: { _ in try await server.authorize(account: account) },
            readZone: { binding, _ in try await server.readZone(binding: binding) }
        )
        return FamilyCloudSession(
            accountID: account,
            root: root,
            familyPermission: { true },
            privateEngine: engine,
            sharedEngine: engine,
            hooks: hooks
        )
    }

    /// Seeds a synced two-device pair (Device A = owner, Device B = participant) sharing `server`.
    static func makeSyncedPair(
        rootA: URL,
        rootB: URL
    ) async throws -> (
        spaceID: UUID,
        server: FakeCloudZoneServer,
        ownerBinding: FamilyZoneBinding,
        participantBinding: FamilyZoneBinding,
        sessionA: FamilyCloudSession,
        sessionB: FamilyCloudSession,
        engineA: SimulatedEngineTransport,
        engineB: SimulatedEngineTransport,
        viewA: FamilyCloudSession.View,
        viewB: FamilyCloudSession.View,
        card: Card,
        initialPayment: Payment
    ) {
        let spaceID = UUID()
        let ownerBinding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: ownerAccount)
        let participantBinding = FamilyZoneBinding(spaceID: spaceID, database: .participantShared, ownerRecordName: ownerAccount)
        let server = FakeCloudZoneServer()
        await server.setAccess(.owner, for: ownerAccount)
        await server.setAccess(.editor, for: participantAccount)

        // Provision owner ready intent + initial local owner ledger with 1 card and 1 payment.
        let ownerScope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: ownerAccount)
        let provisioning = FamilyOwnerProvisioningStore(scope: ownerScope, containerID: containerID, root: rootA)
        let preparing = try provisioning.create(currencyCode: "USD", now: now, calendar: calendar)
        _ = try provisioning.advance(preparing, to: .ready)

        let ownerStorage = FamilyLedgerStorage(scope: ownerScope, root: rootA)
        let empty = try await ownerStorage.createEmpty(currencyCode: "USD", now: now, calendar: calendar)
        let card = Card(name: "Family Card", currencyCode: "USD", tint: .violet, openingBalance: 50_000)
        let initialPayment = Payment(amount: Money(minorUnits: 1_200, currencyCode: "USD"), category: .groceries, cardID: card.id, date: now)
        var seeded = empty.snapshot
        seeded.cards = [card]
        seeded.payments = [initialPayment]
        let committed = try await ownerStorage.commit(seeded, expecting: empty.revision)
        let emptyServer = try FamilyServerSnapshot(binding: ownerBinding, entries: [])
        _ = try await ownerStorage.startOwnerSync(emptyServer: emptyServer, expecting: committed.revision)
        await ownerStorage.close()

        let engineA = SimulatedEngineTransport(server: server, account: ownerAccount)
        let engineB = SimulatedEngineTransport(server: server, account: participantAccount)
        let sessionA = makeSession(account: ownerAccount, root: rootA, server: server, engine: engineA)
        let sessionB = makeSession(account: participantAccount, root: rootB, server: server, engine: engineB)

        _ = try await sessionA.openAuthorized(binding: ownerBinding)
        let viewA = try await sessionA.sync(binding: ownerBinding)
        let viewB = try await sessionB.bootstrapParticipant(binding: participantBinding)
        return (spaceID, server, ownerBinding, participantBinding, sessionA, sessionB, engineA, engineB, viewA, viewB, card, initialPayment)
    }
}

// MARK: - Two-Device In-Memory Sync Simulator Tests

struct FamilyTwoDeviceSimulationTests {
    @Test func concurrentIndependentOfflineTransactionsConvergeWithoutUserConflict() async throws {
        let rootA = TwoDeviceFixture.tempRoot("a")
        let rootB = TwoDeviceFixture.tempRoot("b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let env = try await TwoDeviceFixture.makeSyncedPair(rootA: rootA, rootB: rootB)

        // Device A and Device B both go offline and log independent transactions.
        await env.sessionA.noteNetworkAvailability(false)
        await env.sessionB.noteNetworkAvailability(false)

        let paymentA = Payment(amount: Money(minorUnits: 850, currencyCode: "USD"), category: .groceries, cardID: env.card.id, note: "Coffee A", date: TwoDeviceFixture.now)
        var snapA = env.viewA.ledger.snapshot
        snapA.payments.append(paymentA)
        _ = try await env.sessionA.commitOffline(snapA, expecting: env.viewA.ledger.revision, binding: env.ownerBinding)

        let paymentB = Payment(amount: Money(minorUnits: 1_450, currencyCode: "USD"), category: .transport, cardID: env.card.id, note: "Taxi B", date: TwoDeviceFixture.now)
        var snapB = env.viewB.ledger.snapshot
        snapB.payments.append(paymentB)
        _ = try await env.sessionB.commitOffline(snapB, expecting: env.viewB.ledger.revision, binding: env.participantBinding)

        // Both come online. Device A syncs first, advancing the shared `.plan` guard tag.
        await env.sessionA.noteNetworkAvailability(true)
        await env.sessionB.noteNetworkAvailability(true)

        let syncedA1 = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(syncedA1.ledger.checkpoint?.pendingCount == 0)

        // Device B syncs: fetches A's update, auto-merges cleanly (no conflict), and uploads paymentB with the fresh guard tag.
        let syncedB = try await env.sessionB.sync(binding: env.participantBinding)
        #expect(syncedB.ledger.checkpoint?.blocked == nil)
        #expect(syncedB.ledger.checkpoint?.pendingCount == 0)

        // Device A syncs to pull paymentB.
        let syncedA2 = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(syncedA2.ledger.checkpoint?.blocked == nil)
        #expect(syncedA2.ledger.checkpoint?.pendingCount == 0)

        // Both devices converge to identical snapshots containing initialPayment, paymentA, and paymentB.
        #expect(Set(syncedA2.ledger.snapshot.payments) == Set(syncedB.ledger.snapshot.payments))
        #expect(syncedA2.ledger.snapshot.payments.contains(paymentA))
        #expect(syncedA2.ledger.snapshot.payments.contains(paymentB))
        #expect(syncedA2.ledger.snapshot.cards == syncedB.ledger.snapshot.cards)
        #expect(syncedA2.ledger.snapshot.plan == syncedB.ledger.snapshot.plan)

        await env.sessionA.close()
        await env.sessionB.close()
    }

    @Test func deleteVsEditRaceResolvesDeterministicallyWithoutResurrection() async throws {
        let rootA = TwoDeviceFixture.tempRoot("del-a")
        let rootB = TwoDeviceFixture.tempRoot("del-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let env = try await TwoDeviceFixture.makeSyncedPair(rootA: rootA, rootB: rootB)

        // Device A deletes initialPayment and syncs its tombstone to the server.
        var deletedA = env.viewA.ledger.snapshot
        deletedA.payments.removeAll { $0.id == env.initialPayment.id }
        deletedA.deletedPaymentIDs.append(env.initialPayment.id)
        _ = try await env.sessionA.commit(deletedA, expecting: env.viewA.ledger.revision, binding: env.ownerBinding)
        let syncedA = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(syncedA.ledger.snapshot.payments.isEmpty)
        #expect(syncedA.ledger.snapshot.deletedPaymentIDs == [env.initialPayment.id])

        // Device B edits the same payment offline, then syncs -> must conflict, never resurrecting the deleted payment.
        await env.sessionB.noteNetworkAvailability(false)
        var editedB = env.viewB.ledger.snapshot
        editedB.payments[0].amount = Money(minorUnits: 2_500, currencyCode: "USD")
        editedB.payments[0].planAmount = Money(minorUnits: 2_500, currencyCode: "USD")
        _ = try await env.sessionB.commitOffline(editedB, expecting: env.viewB.ledger.revision, binding: env.participantBinding)
        await env.sessionB.noteNetworkAvailability(true)

        let blockedB = try await env.sessionB.sync(binding: env.participantBinding)
        #expect(blockedB.ledger.checkpoint?.blocked != nil)
        let reviewedHead = try #require(blockedB.ledger.checkpoint?.server.ledgerHead)
        let key = FamilyRecordKey.entity(.payment, env.initialPayment.id)

        // Attempting to resurrect the tombstoned payment with `.keepLocal` must be refused.
        await #expect(throws: FamilyRecordError.inconsistentDeletion) {
            _ = try await env.sessionB.resolveConflict(
                binding: env.participantBinding,
                expecting: blockedB.ledger.revision,
                reviewedHead: reviewedHead,
                choices: [key: .keepLocal]
            )
        }

        // Accepting the remote tombstone resolves cleanly and converges both devices with zero resurrection.
        let resolvedB = try await env.sessionB.resolveConflict(
            binding: env.participantBinding,
            expecting: blockedB.ledger.revision,
            reviewedHead: reviewedHead,
            choices: [key: .keepRemote]
        )
        #expect(resolvedB.ledger.checkpoint?.blocked == nil)
        let finalB = try await env.sessionB.sync(binding: env.participantBinding)
        let finalA = try await env.sessionA.sync(binding: env.ownerBinding)

        #expect(finalA.ledger.snapshot.payments.isEmpty)
        #expect(finalB.ledger.snapshot.payments.isEmpty)
        #expect(finalA.ledger.snapshot.deletedPaymentIDs == [env.initialPayment.id])
        #expect(finalB.ledger.snapshot.deletedPaymentIDs == [env.initialPayment.id])

        await env.sessionA.close()
        await env.sessionB.close()
    }

    @Test func droppedUploadAcknowledgementRetryIsIdempotentAndConverges() async throws {
        let rootA = TwoDeviceFixture.tempRoot("drop-a")
        let rootB = TwoDeviceFixture.tempRoot("drop-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let env = try await TwoDeviceFixture.makeSyncedPair(rootA: rootA, rootB: rootB)
        let sendsBefore = await env.engineA.sendCount
        let commitsBefore = await env.server.commitCount

        let payment = Payment(amount: Money(minorUnits: 3_300, currencyCode: "USD"), category: .bills, cardID: env.card.id, note: "Dropped ack test", date: TwoDeviceFixture.now)
        var snapA = env.viewA.ledger.snapshot
        snapA.payments.append(payment)
        _ = try await env.sessionA.commit(snapA, expecting: env.viewA.ledger.revision, binding: env.ownerBinding)

        // Fault injection: server commits the batch atomically, then drops the response with `.networkFailure`.
        await env.server.dropNextAck(for: TwoDeviceFixture.ownerAccount)
        await #expect(throws: FamilyCloudTransportError.cloudFailure(code: CKError.Code.networkFailure.rawValue, retryAfter: nil)) {
            _ = try await env.sessionA.sync(binding: env.ownerBinding)
        }
        #expect(await env.server.commitCount == commitsBefore + 1)
        #expect(await env.engineA.sendCount == sendsBefore + 1)

        // Retry sync: recoverUpload observes the already-committed head & record and must NOT send a duplicate batch.
        let recoveredA = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(recoveredA.ledger.checkpoint?.inFlight == nil)
        #expect(recoveredA.ledger.checkpoint?.pendingCount == 0)
        #expect(await env.engineA.sendCount == sendsBefore + 1)
        #expect(await env.server.commitCount == commitsBefore + 1)

        // Device B syncs and receives `payment` exactly once.
        let syncedB = try await env.sessionB.sync(binding: env.participantBinding)
        #expect(syncedB.ledger.snapshot.payments.filter { $0.id == payment.id }.count == 1)
        #expect(Set(recoveredA.ledger.snapshot.payments) == Set(syncedB.ledger.snapshot.payments))

        await env.sessionA.close()
        await env.sessionB.close()
    }

    @Test func outOfOrderRemoteFetchDeliveryConvergesToIdenticalSnapshot() async throws {
        let rootA = TwoDeviceFixture.tempRoot("ooo-a")
        let rootB = TwoDeviceFixture.tempRoot("ooo-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let env = try await TwoDeviceFixture.makeSyncedPair(rootA: rootA, rootB: rootB)

        // Device A commits 5 payments across two synced batches.
        var snap = env.viewA.ledger.snapshot
        for i in 1...3 {
            snap.payments.append(Payment(amount: Money(minorUnits: i * 100, currencyCode: "USD"), category: .groceries, cardID: env.card.id, note: "Batch1-\(i)", date: TwoDeviceFixture.now))
        }
        let c1 = try await env.sessionA.commit(snap, expecting: env.viewA.ledger.revision, binding: env.ownerBinding)
        let s1 = try await env.sessionA.sync(binding: env.ownerBinding)
        snap = s1.ledger.snapshot
        for i in 4...5 {
            snap.payments.append(Payment(amount: Money(minorUnits: i * 100, currencyCode: "USD"), category: .transport, cardID: env.card.id, note: "Batch2-\(i)", date: TwoDeviceFixture.now))
        }
        _ = try await env.sessionA.commit(snap, expecting: s1.ledger.revision, binding: env.ownerBinding)
        let s2 = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(c1.ledger.revision != s2.ledger.revision)

        // Deliver remote records to Device B in reversed order relative to commit order.
        await env.server.setReverseNextFetch(true)
        let syncedB = try await env.sessionB.sync(binding: env.participantBinding)
        #expect(syncedB.ledger.checkpoint?.pendingCount == 0)
        #expect(Set(s2.ledger.snapshot.payments) == Set(syncedB.ledger.snapshot.payments))
        #expect(syncedB.ledger.snapshot.payments.count == 6)

        await env.sessionA.close()
        await env.sessionB.close()
    }

    @Test func limitExceededAndHeavyMultilingualUnicodeNotesFailSafelyWithoutRetryLoop() async throws {
        let rootA = TwoDeviceFixture.tempRoot("uni-a")
        let rootB = TwoDeviceFixture.tempRoot("uni-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let env = try await TwoDeviceFixture.makeSyncedPair(rootA: rootA, rootB: rootB)

        // Heavy multilingual note (English, Russian, Kazakh Cyrillic, emoji) under individual record cap.
        let sample = "Groceries · Продукты · Азық-түлік 🛒 өңүқғһі — "
        let heavyNote = String(repeating: sample, count: 250)
        let unicodePayment = Payment(
            amount: Money(minorUnits: 4_200, currencyCode: "USD"),
            category: .groceries,
            cardID: env.card.id,
            note: heavyNote,
            date: TwoDeviceFixture.now
        )
        var snap = env.viewA.ledger.snapshot
        snap.payments.append(unicodePayment)
        _ = try await env.sessionA.commit(snap, expecting: env.viewA.ledger.revision, binding: env.ownerBinding)

        // Inject server `.limitExceeded` and verify schedule enters `.needsAttention` (no infinite automatic retry loop).
        let limitError = FamilyCloudTransportError.cloudFailure(code: CKError.Code.limitExceeded.rawValue, retryAfter: nil)
        await env.server.injectNextSendError(limitError, for: TwoDeviceFixture.ownerAccount)

        var schedule = FamilySyncSchedule()
        do {
            _ = try await env.sessionA.sync(binding: env.ownerBinding)
            Issue.record("Expected limitExceeded error")
        } catch {
            #expect(error as? FamilyCloudTransportError == limitError)
            schedule.failed(error, now: TwoDeviceFixture.now, jitter: 0)
        }
        #expect(schedule.status == .needsAttention)
        #expect(!schedule.due(at: TwoDeviceFixture.now.addingTimeInterval(3600), explicitRetry: false, authorizationTrigger: true))
        #expect(schedule.due(at: TwoDeviceFixture.now, explicitRetry: true, authorizationTrigger: false))

        // Verify local ledger preserved the exact multilingual note without data loss.
        let preserved = try await env.sessionA.openAuthorized(binding: env.ownerBinding)
        #expect(preserved.ledger.snapshot.payments.first(where: { $0.id == unicodePayment.id })?.note == heavyNote)

        // After fault clears, explicit retry recovers and delivers byte-for-byte identical Unicode note to Device B.
        let recoveredA = try await env.sessionA.sync(binding: env.ownerBinding)
        #expect(recoveredA.ledger.checkpoint?.pendingCount == 0)
        let syncedB = try await env.sessionB.sync(binding: env.participantBinding)
        #expect(syncedB.ledger.snapshot.payments.first(where: { $0.id == unicodePayment.id })?.note == heavyNote)

        await env.sessionA.close()
        await env.sessionB.close()
    }

    @Test func midCreationCrashEmptyZoneFailsClosedWithoutCorruptingLocalState() async throws {
        let rootB = TwoDeviceFixture.tempRoot("crash-b")
        defer { try? FileManager.default.removeItem(at: rootB) }

        // Server has an empty owner zone left behind by a crashed Device A before `.plan` seed upload.
        let spaceID = UUID()
        let ownerBinding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: TwoDeviceFixture.ownerAccount)
        let server = FakeCloudZoneServer()
        await server.setAccess(.owner, for: TwoDeviceFixture.ownerAccount)
        let engineB = SimulatedEngineTransport(server: server, account: TwoDeviceFixture.ownerAccount)
        let sessionB = TwoDeviceFixture.makeSession(account: TwoDeviceFixture.ownerAccount, root: rootB, server: server, engine: engineB)

        // Fresh Device B attempting restoreOwned against the empty zone must fail closed without writing corrupt disk state.
        await #expect(throws: FamilyRecordError.missingPlan) {
            _ = try await sessionB.restoreOwned(binding: ownerBinding, archive: false)
        }
        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: TwoDeviceFixture.ownerAccount)
        let ledgerURL = scope.ledgerDirectory(in: rootB).appending(path: "family-ledger-v1.json")
        #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
        #expect(await sessionB.registeredBindings().isEmpty)

        await sessionB.close()
    }
}
