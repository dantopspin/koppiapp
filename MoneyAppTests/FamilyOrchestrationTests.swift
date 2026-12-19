@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

// MARK: - Deterministic Test Doubles

private actor MockAutomaticSyncSession: FamilyAutomaticSyncSession {
    struct SyncOutcome: Sendable {
        let result: Result<FamilyCloudSession.View, any Error>
        let delay: Duration?
    }

    private let root: URL
    private let accountID: String
    private let containerID: String
    private var bindings: [FamilyZoneBinding]
    private var outcomes: [UUID: [SyncOutcome]] = [:]
    private(set) var networkStates: [Bool] = []
    private(set) var syncCalls: [UUID] = []
    private(set) var activeSyncCount = 0
    private(set) var maxConcurrentSyncs = 0
    private(set) var closed = false
    private var networkGate: CheckedContinuation<Void, Never>?
    private var pauseNextNetworkCall = false
    private var networkCallEntered: CheckedContinuation<Void, Never>?
    private var syncGate: CheckedContinuation<Void, Never>?
    private var pauseNextSyncCall = false
    private var syncCallEntered: CheckedContinuation<Void, Never>?

    init(root: URL, accountID: String = "owner-acct", containerID: String = "iCloud.com.dantopspin.moneyapp.test",
         bindings: [FamilyZoneBinding] = []) {
        self.root = root
        self.accountID = accountID
        self.containerID = containerID
        self.bindings = bindings
    }

    func setBindings(_ next: [FamilyZoneBinding]) { bindings = next }

    func enqueue(spaceID: UUID, outcome: SyncOutcome) {
        outcomes[spaceID, default: []].append(outcome)
    }

    func pauseNextNetworkNotification() {
        pauseNextNetworkCall = true
    }

    func waitForNetworkNotificationEntry() async {
        if networkGate != nil { return }
        await withCheckedContinuation { continuation in
            networkCallEntered = continuation
        }
    }

    func resumeNetworkNotification() {
        networkGate?.resume()
        networkGate = nil
    }

    func pauseNextSync() {
        pauseNextSyncCall = true
    }

    func waitForSyncEntry() async {
        if syncGate != nil { return }
        await withCheckedContinuation { continuation in
            syncCallEntered = continuation
        }
    }

    func resumeSync() {
        syncGate?.resume()
        syncGate = nil
    }

    func close() async {
        closed = true
    }

    func noteNetworkAvailability(_ available: Bool) async {
        if pauseNextNetworkCall {
            pauseNextNetworkCall = false
            await withCheckedContinuation { continuation in
                networkGate = continuation
                networkCallEntered?.resume()
                networkCallEntered = nil
            }
        }
        networkStates.append(available)
    }

    func registeredBindings() async -> [FamilyZoneBinding] {
        closed ? [] : bindings
    }

    func retryStore(for binding: FamilyZoneBinding) async throws -> FamilySyncScheduleStore {
        let scope = try FamilySpaceScope(spaceID: binding.spaceID, accountIdentifier: accountID)
        return FamilySyncScheduleStore(scope: scope, containerID: containerID, binding: binding, root: root)
    }

    func sync(binding: FamilyZoneBinding) async throws -> FamilyCloudSession.View {
        syncCalls.append(binding.spaceID)
        activeSyncCount += 1
        maxConcurrentSyncs = max(maxConcurrentSyncs, activeSyncCount)
        defer { activeSyncCount -= 1 }

        guard var queue = outcomes[binding.spaceID], !queue.isEmpty else {
            throw FamilyCloudTransportError.incompleteRemote
        }
        let next = queue.removeFirst()
        outcomes[binding.spaceID] = queue
        if pauseNextSyncCall {
            pauseNextSyncCall = false
            await withCheckedContinuation { continuation in
                syncGate = continuation
                syncCallEntered?.resume()
                syncCallEntered = nil
            }
        }
        if let delay = next.delay {
            try await Task.sleep(for: delay)
        }
        return try next.result.get()
    }
}

private actor MockCloudEngineTransport: FamilyCloudEngineTransport {
    private var invalidated = false
    private let sendHandler: @Sendable (FamilyUploadAttempt, CKRecordZone.ID) async throws -> [FamilyServerRecord]
    private let persistError: (any Error)?
    private(set) var sendCount = 0
    private(set) var persistCount = 0

    init(
        persistError: (any Error)? = nil,
        sendHandler: @escaping @Sendable (FamilyUploadAttempt, CKRecordZone.ID) async throws -> [FamilyServerRecord] = { attempt, _ in
            attempt.items.map { item in
                FamilyServerRecord(
                    value: item.value,
                    systemFields: Data([2]),
                    ledgerHead: item.value.key == .plan ? attempt.id : nil
                )
            }
        }
    ) {
        self.persistError = persistError
        self.sendHandler = sendHandler
    }

    func isInvalidated() async -> Bool { invalidated }

    func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord] {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        sendCount += 1
        return try await sendHandler(attempt, zoneID)
    }

    func persistAfterFinancialCommit() async throws {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        persistCount += 1
        if let persistError { throw persistError }
    }

    func close() async {
        invalidated = true
    }
}

private actor AuthorizationSwitch {
    private var accessBySpace: [UUID: Result<FamilyCloudSession.Access, any Error>] = [:]

    func set(_ result: Result<FamilyCloudSession.Access, any Error>, for spaceID: UUID) {
        accessBySpace[spaceID] = result
    }

    func authorize(_ binding: FamilyZoneBinding) throws -> FamilyCloudSession.Access {
        guard let result = accessBySpace[binding.spaceID] else {
            throw FamilyCloudTransportError.accessDenied
        }
        return try result.get()
    }
}

// MARK: - Helpers

private enum OrchestrationFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let calendar = Calendar(identifier: .gregorian)

    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "koppi-orch-" + UUID().uuidString)
    }

    static func seedRemoteSnapshot(spaceID: UUID, ownerAccount: String, database: FamilyZoneBinding.Database) throws -> (FamilyZoneBinding, FamilyServerSnapshot, Card) {
        let binding = FamilyZoneBinding(spaceID: spaceID, database: database, ownerRecordName: ownerAccount)
        let card = Card(name: "Family Card", currencyCode: "USD", tint: .violet, openingBalance: 10_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: calendar)
        snapshot.cards = [card]
        let payment = Payment(amount: Money(minorUnits: 500, currencyCode: "USD"), category: .groceries, cardID: card.id, date: now)
        snapshot.payments = [payment]
        let head = UUID()
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Build valid records via FamilyRecordCodec using an isolated temporary owner checkpoint.
        let records = try makeRecords(spaceID: spaceID, snapshot: snapshot)
        let entries = records.records.values.map { record in
            FamilyServerRecord(value: record, systemFields: Data([1]), ledgerHead: record.key == .plan ? head : nil)
        }
        let remote = try FamilyServerSnapshot(binding: binding, entries: entries)
        return (binding, remote, card)
    }

    private static func makeRecords(spaceID: UUID, snapshot: MoneySnapshot) throws -> FamilyRecordSet {
        var list: [FamilyRecord] = [
            FamilyRecord(spaceID: spaceID, body: .plan(snapshot.plan))
        ]
        for card in snapshot.cards { list.append(FamilyRecord(spaceID: spaceID, body: .card(card))) }
        for payment in snapshot.payments { list.append(FamilyRecord(spaceID: spaceID, body: .payment(payment))) }
        return try FamilyRecordSet(spaceID: spaceID, records: list)
    }

    static func makeView(root: URL, accountID: String, binding: FamilyZoneBinding) async throws -> FamilyCloudSession.View {
        let (_, remote, _) = try seedRemoteSnapshot(spaceID: binding.spaceID, ownerAccount: binding.ownerRecordName, database: binding.database)
        let scope = try FamilySpaceScope(spaceID: binding.spaceID, accountIdentifier: accountID)
        let storage = FamilyLedgerStorage(scope: scope, root: root)
        let opened: FamilyLedgerStorage.Opened
        if binding.database == .ownerPrivate {
            opened = try await storage.createRestoredOwner(remote: remote)
        } else {
            opened = try await storage.createJoined(remote: remote)
        }
        await storage.close()
        return FamilyCloudSession.View(ledger: opened, access: .editor, commerceAllowsWrite: true, writeRestriction: nil)
    }
}

// MARK: - 1. FamilyAutomaticSync Orchestration Tests

struct FamilyAutomaticSyncOrchestrationTests {
    @Test func connectivityFlapsConvergeAndDoNotSyncWhenOffline() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let spaceID = UUID()
        let binding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: "owner-acct")
        let view = try await OrchestrationFixture.makeView(root: root, accountID: "owner-acct", binding: binding)
        let mock = MockAutomaticSyncSession(root: root, bindings: [binding])
        await mock.enqueue(spaceID: spaceID, outcome: .init(result: .success(view), delay: nil))

        let driver = FamilyAutomaticSync(session: mock, debounceDuration: .milliseconds(15))

        // Rapid online -> offline while first noteNetworkAvailability is suspended.
        await mock.pauseNextNetworkNotification()
        let goOnline = Task { await driver.connectivityChanged(true) }
        await mock.waitForNetworkNotificationEntry()
        let goOffline = Task { await driver.connectivityChanged(false) }
        try await Task.sleep(for: .milliseconds(10))
        await mock.resumeNetworkNotification()
        await goOnline.value
        await goOffline.value

        try await Task.sleep(for: .milliseconds(40))
        #expect(await mock.networkStates.last == false)
        #expect(await mock.syncCalls.isEmpty)

        // Rapid online -> offline -> online must converge to true and run sync.
        await mock.pauseNextNetworkNotification()
        let online1 = Task { await driver.connectivityChanged(true) }
        await mock.waitForNetworkNotificationEntry()
        let offline1 = Task { await driver.connectivityChanged(false) }
        let online2 = Task { await driver.connectivityChanged(true) }
        try await Task.sleep(for: .milliseconds(10))
        await mock.resumeNetworkNotification()
        await online1.value
        await offline1.value
        await online2.value

        try await Task.sleep(for: .milliseconds(50))
        #expect(await mock.networkStates.last == true)
        #expect(await mock.syncCalls == [spaceID])
        await driver.accountChanged()
    }

    @Test func criticalEventsAreDeliveredUnderHighFrequencyStatusUpdates() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let revokedSpace = UUID()
        let authSpace = UUID()
        let noisySpace = UUID()
        let revokedBinding = FamilyZoneBinding(spaceID: revokedSpace, database: .participantShared, ownerRecordName: "other")
        let authBinding = FamilyZoneBinding(spaceID: authSpace, database: .ownerPrivate, ownerRecordName: "owner-acct")
        let noisyBinding = FamilyZoneBinding(spaceID: noisySpace, database: .ownerPrivate, ownerRecordName: "owner-acct")
        let noisyView = try await OrchestrationFixture.makeView(root: root, accountID: "owner-acct", binding: noisyBinding)

        let mock = MockAutomaticSyncSession(root: root, bindings: [revokedBinding, authBinding, noisyBinding])
        await mock.enqueue(spaceID: revokedSpace, outcome: .init(result: .failure(FamilyCloudTransportError.membershipRevoked), delay: nil))
        await mock.enqueue(spaceID: authSpace, outcome: .init(result: .failure(FamilyCloudTransportError.accountUnavailable), delay: nil))
        for _ in 0..<40 {
            await mock.enqueue(spaceID: noisySpace, outcome: .init(result: .success(noisyView), delay: nil))
        }

        let driver = FamilyAutomaticSync(session: mock, debounceDuration: .milliseconds(5))
        await driver.connectivityChanged(true)
        // Drive 36 background passes (>72 non-critical refreshing/current events) BEFORE reading driver.events.
        for _ in 0..<36 {
            await driver.backgroundPass()
        }
        await driver.accountChanged()

        var delivered: [FamilyAutomaticSync.Event] = []
        for await event in driver.events {
            delivered.append(event)
        }
        #expect(delivered.contains(.init(binding: revokedBinding, status: .revoked)))
        #expect(delivered.contains(.init(binding: authBinding, status: .reauthorizationRequired)))
        #expect(delivered.contains(.init(binding: nil, status: .accountClosed)))
        #expect(delivered.filter { !$0.status.isCritical }.count <= 64)
    }

    @Test func retryHonorsRetryAfterPreventsOverlapAndStopsAfterTerminalState() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let spaceA = UUID()
        let spaceB = UUID()
        let bindingA = FamilyZoneBinding(spaceID: spaceA, database: .ownerPrivate, ownerRecordName: "owner-acct")
        let bindingB = FamilyZoneBinding(spaceID: spaceB, database: .participantShared, ownerRecordName: "other")
        let viewA = try await OrchestrationFixture.makeView(root: root, accountID: "owner-acct", binding: bindingA)

        let mock = MockAutomaticSyncSession(root: root, bindings: [bindingA, bindingB])
        // First pass: spaceA succeeds slowly (tests overlap prevention), spaceB is revoked.
        await mock.enqueue(spaceID: spaceA, outcome: .init(result: .success(viewA), delay: .milliseconds(40)))
        await mock.enqueue(spaceID: spaceB, outcome: .init(result: .failure(FamilyCloudTransportError.membershipRevoked), delay: nil))
        // Second pass: spaceA hits CloudKit rate limit with 900s retryAfter.
        await mock.enqueue(spaceID: spaceA, outcome: .init(
            result: .failure(FamilyCloudTransportError.cloudFailure(code: CKError.Code.requestRateLimited.rawValue, retryAfter: 900)),
            delay: nil
        ))
        // Should NOT be consumed while retryAfter is active.
        await mock.enqueue(spaceID: spaceA, outcome: .init(result: .success(viewA), delay: nil))

        let driver = FamilyAutomaticSync(session: mock, debounceDuration: .milliseconds(5))
        await driver.connectivityChanged(true)

        // Start pass 1 and pause deterministically inside sync(binding:) before firing overlapping triggers.
        await mock.pauseNextSync()
        let pass1 = Task { await driver.backgroundPass() }
        await mock.waitForSyncEntry()
        await driver.request(.localMutation)
        await driver.request(.foreground)
        await mock.resumeSync()
        await pass1.value

        // Wait for the coalesced second pass to run and hit the 900s rate limit.
        for _ in 0..<40 {
            if await mock.syncCalls.filter({ $0 == spaceA }).count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let callsAfterRateLimit = await mock.syncCalls
        #expect(await mock.maxConcurrentSyncs == 1)
        // spaceB was revoked on pass 1 and must never be retried.
        #expect(callsAfterRateLimit.filter { $0 == spaceB }.count == 1)
        #expect(callsAfterRateLimit.filter { $0 == spaceA }.count == 2)

        // Even an explicit manual retry must honor the 900s server retryAfter deadline.
        await driver.request(.manual)
        await driver.backgroundPass()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await mock.syncCalls == callsAfterRateLimit)

        // After accountChanged, no further syncs can run.
        await driver.accountChanged()
        await driver.request(.manual)
        await driver.backgroundPass()
        #expect(await mock.closed)
        #expect(await mock.syncCalls == callsAfterRateLimit)
    }
}

// MARK: - 2. FamilyCloudSession Orchestration Tests

struct FamilyCloudSessionOrchestrationTests {
    @Test func discoverJoinedBindingsQuarantinesRevokedZoneAndReturnsValidZone() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let participantAccount = "participant-acct"
        let ownerAccount = "owner-acct"
        let revokedSpace = UUID()
        let validSpace = UUID()
        let revokedZone = CKRecordZone(zoneID: CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: revokedSpace), ownerName: ownerAccount))
        let validZone = CKRecordZone(zoneID: CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: validSpace), ownerName: ownerAccount))

        let auth = AuthorizationSwitch()
        await auth.set(.failure(FamilyCloudTransportError.membershipRevoked), for: revokedSpace)
        await auth.set(.success(.editor), for: validSpace)

        let hooks = FamilyCloudSessionTransportHooks(
            containerID: "iCloud.com.dantopspin.moneyapp.test",
            userRecordName: { participantAccount },
            sharedRecordZones: { [revokedZone, validZone] },
            authorizeShare: { binding in try await auth.authorize(binding) }
        )
        let session = FamilyCloudSession(
            accountID: participantAccount,
            root: root,
            familyPermission: { true },
            privateEngine: MockCloudEngineTransport(),
            sharedEngine: MockCloudEngineTransport(),
            hooks: hooks
        )

        let discovered = try await session.discoverJoinedBindings()
        let validBinding = FamilyZoneBinding(spaceID: validSpace, database: .participantShared, ownerRecordName: ownerAccount)
        let revokedBinding = FamilyZoneBinding(spaceID: revokedSpace, database: .participantShared, ownerRecordName: ownerAccount)
        #expect(discovered == [validBinding])

        let revokedScope = try FamilySpaceScope(spaceID: revokedSpace, accountIdentifier: participantAccount)
        let quarantine = FamilyMembershipQuarantine(scope: revokedScope, containerID: "iCloud.com.dantopspin.moneyapp.test", root: root)
        #expect(try quarantine.isQuarantined(revokedBinding))
        await session.close()
    }

    @Test func syncSucceedsWhenAuxiliaryEngineStatePersistenceFails() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let participantAccount = "participant-acct"
        let ownerAccount = "owner-acct"
        let spaceID = UUID()
        let (binding, remote, card) = try OrchestrationFixture.seedRemoteSnapshot(
            spaceID: spaceID, ownerAccount: ownerAccount, database: .participantShared
        )

        let sharedEngine = MockCloudEngineTransport(persistError: CocoaError(.fileWriteOutOfSpace))
        let hooks = FamilyCloudSessionTransportHooks(
            containerID: "iCloud.com.dantopspin.moneyapp.test",
            userRecordName: { participantAccount },
            authorizeShare: { _ in .editor },
            readZone: { _, _ in remote }
        )
        let session = FamilyCloudSession(
            accountID: participantAccount,
            root: root,
            familyPermission: { true },
            privateEngine: MockCloudEngineTransport(),
            sharedEngine: sharedEngine,
            hooks: hooks
        )

        let joined = try await session.bootstrapParticipant(binding: binding)
        var edited = joined.ledger.snapshot
        let added = Payment(amount: Money(minorUnits: 750, currencyCode: "USD"), category: .groceries, cardID: card.id, date: OrchestrationFixture.now)
        edited.payments.append(added)
        let committed = try await session.commit(edited, expecting: joined.ledger.revision, binding: binding)
        #expect(committed.ledger.checkpoint?.pendingCount == 1)

        // sync() sends, acknowledges durably, then hits CocoaError(.fileWriteOutOfSpace) in persistAfterFinancialCommit().
        // The sync must still succeed without rolling back or re-failing the committed acknowledgement.
        let synced = try await session.sync(binding: binding)
        #expect(synced.ledger.checkpoint?.pendingCount == 0)
        #expect(synced.ledger.snapshot.payments.contains(added))
        #expect(await sharedEngine.sendCount == 1)
        #expect(await sharedEngine.persistCount == 1)
        await session.close()

        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: participantAccount)
        let reopened = FamilyLedgerStorage(scope: scope, root: root)
        let persisted = try await reopened.openExisting()
        #expect(persisted.checkpoint?.pendingCount == 0)
        #expect(persisted.snapshot.payments.contains(added))
        await reopened.close()
    }

    @Test func saveFailureSelectionPrefersRootCauseOverBatchRequestFailed() {
        let batchFailed = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.Code.batchRequestFailed.rawValue))
        let permissionDenied = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.Code.permissionFailure.rawValue))
        let limitExceeded = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.Code.limitExceeded.rawValue))
        let serverChanged = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.Code.serverRecordChanged.rawValue))

        #expect(
            FamilyCloudDatabaseEngine.selectSaveFailure(from: [batchFailed, permissionDenied]) ==
            .cloudFailure(code: CKError.Code.permissionFailure.rawValue, retryAfter: nil)
        )
        #expect(
            FamilyCloudDatabaseEngine.selectSaveFailure(from: [batchFailed, limitExceeded, batchFailed]) ==
            .cloudFailure(code: CKError.Code.limitExceeded.rawValue, retryAfter: nil)
        )
        #expect(
            FamilyCloudDatabaseEngine.selectSaveFailure(from: [batchFailed, serverChanged]) ==
            .cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
        )
        #expect(
            FamilyCloudDatabaseEngine.selectSaveFailure(from: [batchFailed]) ==
            .cloudFailure(code: CKError.Code.batchRequestFailed.rawValue, retryAfter: nil)
        )
        #expect(FamilyCloudDatabaseEngine.selectSaveFailure(from: []) == nil)
    }

    @Test func participantRevocationBlocksWritesAndPreservesLedgerOnDisk() async throws {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let participantAccount = "participant-acct"
        let ownerAccount = "owner-acct"
        let spaceID = UUID()
        let (binding, remote, card) = try OrchestrationFixture.seedRemoteSnapshot(
            spaceID: spaceID, ownerAccount: ownerAccount, database: .participantShared
        )

        let auth = AuthorizationSwitch()
        await auth.set(.success(.editor), for: spaceID)
        let sharedEngine = MockCloudEngineTransport()
        let hooks = FamilyCloudSessionTransportHooks(
            containerID: "iCloud.com.dantopspin.moneyapp.test",
            userRecordName: { participantAccount },
            authorizeShare: { b in try await auth.authorize(b) },
            readZone: { _, _ in remote }
        )
        let session = FamilyCloudSession(
            accountID: participantAccount,
            root: root,
            familyPermission: { true },
            privateEngine: MockCloudEngineTransport(),
            sharedEngine: sharedEngine,
            hooks: hooks
        )

        let joined = try await session.bootstrapParticipant(binding: binding)
        await session.noteNetworkAvailability(false)
        var offlineEdit = joined.ledger.snapshot
        let unsyncedPayment = Payment(amount: Money(minorUnits: 990, currencyCode: "USD"), category: .transport, cardID: card.id, date: OrchestrationFixture.now)
        offlineEdit.payments.append(unsyncedPayment)
        let staged = try await session.commitOffline(offlineEdit, expecting: joined.ledger.revision, binding: binding)
        #expect(staged.ledger.checkpoint?.pendingCount == 1)

        // Participant is revoked remotely, then device regains connectivity.
        await auth.set(.failure(FamilyCloudTransportError.membershipRevoked), for: spaceID)
        await session.noteNetworkAvailability(true)

        await #expect(throws: FamilyCloudTransportError.membershipRevoked) {
            _ = try await session.sync(binding: binding)
        }
        #expect(await sharedEngine.sendCount == 0)

        // Further writes / opens remain blocked.
        await #expect(throws: FamilyCloudTransportError.membershipRevoked) {
            _ = try await session.openAuthorized(binding: binding)
        }

        // Quarantine marker is persisted AND family-ledger-v1.json still holds the unsynced payment intact.
        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: participantAccount)
        let quarantine = FamilyMembershipQuarantine(scope: scope, containerID: "iCloud.com.dantopspin.moneyapp.test", root: root)
        #expect(try quarantine.isQuarantined(binding))

        let ledgerURL = scope.ledgerDirectory(in: root).appending(path: "family-ledger-v1.json")
        #expect(FileManager.default.fileExists(atPath: ledgerURL.path))
        let storage = FamilyLedgerStorage(scope: scope, root: root)
        let preserved = try await storage.openExisting()
        #expect(preserved.snapshot.payments.contains(unsyncedPayment))
        #expect(preserved.checkpoint?.pendingCount == 1)
        await storage.close()
        await session.close()
    }
}

// MARK: - 3. FamilyManagementModel & FamilyInvitationInbox Tests

@MainActor
struct FamilyManagementAndInboxTests {
    private func makeSessionAndDriver(root: URL, accountID: String = "owner-acct") -> (FamilyCloudSession, FamilyAutomaticSync) {
        let hooks = FamilyCloudSessionTransportHooks(
            containerID: "iCloud.com.dantopspin.moneyapp.test",
            userRecordName: { accountID },
            sharedRecordZones: { [] },
            privateRecordZones: { [] }
        )
        let session = FamilyCloudSession(
            accountID: accountID,
            root: root,
            familyPermission: { true },
            privateEngine: MockCloudEngineTransport(),
            sharedEngine: MockCloudEngineTransport(),
            hooks: hooks
        )
        let driver = FamilyAutomaticSync(session: session, debounceDuration: .milliseconds(5))
        return (session, driver)
    }

    @Test func accountClosedClearsInvitationInboxEvenWhenModelInactive() async {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, driver) = makeSessionAndDriver(root: root)
        let purchases = PurchaseManager(includeFamilyProducts: true, startBackgroundTasks: false)
        let inbox = FamilyInvitationInbox()
        let zoneID = CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: UUID()), ownerName: "other")
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)

        // Case A: model has never been activated (available == false).
        inbox.receive(containerIdentifier: "iCloud.com.dantopspin.moneyapp.test", shareRecordID: shareID)
        let model = FamilyManagementModel(session: session, driver: driver, purchases: purchases, inbox: inbox)
        #expect(!model.available)
        #expect(inbox.pending.count == 1)

        model.receive(.init(binding: nil, status: .accountClosed))
        #expect(inbox.pending.isEmpty)

        // Case B: model was activated then invalidated for AppLock (accountChanged: false -> available == false).
        let (session2, driver2) = makeSessionAndDriver(root: root)
        let model2 = FamilyManagementModel(session: session2, driver: driver2, purchases: purchases, inbox: inbox)
        await model2.activate()
        inbox.receive(containerIdentifier: "iCloud.com.dantopspin.moneyapp.test", shareRecordID: shareID)
        let lockTask = model2.invalidate(accountChanged: false)
        await lockTask.value
        #expect(!model2.available)
        #expect(inbox.pending.count == 1)

        model2.receive(.init(binding: nil, status: .accountClosed))
        #expect(inbox.pending.isEmpty)
        await session.close()
        await session2.close()
    }

    @Test func unresolvedEntitlementGatesDestructiveFallbackAndPaywallPrompt() async {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, driver) = makeSessionAndDriver(root: root)
        let purchases = PurchaseManager(includeFamilyProducts: true, startBackgroundTasks: false)
        let inbox = FamilyInvitationInbox()
        let model = FamilyManagementModel(session: session, driver: driver, purchases: purchases, inbox: inbox)
        await model.activate()

        // While offline/unresolved, neither the paywall prompt nor the destructive "Stop sharing" fallback may show.
        #expect(purchases.familyEntitlement == .unresolved)
        #expect(!model.canManage)
        #expect(!model.canCreate)
        #expect(!model.canJoin)
        #expect(!model.showsFamilyPlanPrompt)
        #expect(!model.showsOwnerStopFallback)

        // Once resolved as entitled, owner management unlocks and neither fallback nor paywall prompt shows.
        let now = OrchestrationFixture.now
        let familyEvidence = PurchaseMembership.Evidence(
            transactionID: 1,
            originalID: 1,
            productID: PurchaseProductRegistry.familyYearly,
            ownership: .purchased,
            purchasedAt: now.addingTimeInterval(-3600),
            signedAt: now.addingTimeInterval(-60),
            subscriptionGroupID: "family-group",
            allowed: true,
            accessEnd: now.addingTimeInterval(86_400)
        )
        let entitled = PurchaseMembership.resolving([familyEvidence], now: now)
        purchases.applyMembershipForTesting(entitled)
        #expect(purchases.familyEntitlement == .entitled)
        #expect(model.canManage)
        #expect(model.canCreate)
        #expect(model.canJoin)
        #expect(!model.showsFamilyPlanPrompt)
        #expect(!model.showsOwnerStopFallback)

        // Once resolved as notEntitled, both the paywall prompt and owner stop fallback become eligible.
        let notEntitled = PurchaseMembership.resolving([], now: now)
        purchases.applyMembershipForTesting(notEntitled)
        #expect(purchases.familyEntitlement == .notEntitled)
        #expect(!model.canManage)
        #expect(model.showsFamilyPlanPrompt)
        #expect(model.showsOwnerStopFallback)

        let closeTask = model.invalidate(accountChanged: false)
        await closeTask.value
    }

    @Test func coldLaunchInvitationSurvivesUntilExplicitlyHandled() async {
        let root = OrchestrationFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = FamilyInvitationInbox()
        let zoneID = CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: UUID()), ownerName: "owner-acct")
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)

        // Simulate cold-launch delivery BEFORE model construction or activation (and duplicate coalescing).
        inbox.receive(containerIdentifier: "iCloud.com.dantopspin.moneyapp.test", shareRecordID: shareID)
        inbox.receive(containerIdentifier: "iCloud.com.dantopspin.moneyapp.test", shareRecordID: shareID)
        #expect(inbox.pending.count == 1)
        let invitationID = inbox.pending[0].id

        let (session, driver) = makeSessionAndDriver(root: root)
        let purchases = PurchaseManager(includeFamilyProducts: true, startBackgroundTasks: false)
        let model = FamilyManagementModel(session: session, driver: driver, purchases: purchases, inbox: inbox)
        await model.activate()

        // Activation must preserve the buffered invitation without auto-accepting it.
        #expect(model.available)
        #expect(inbox.pending.count == 1)
        #expect(inbox.pending[0].id == invitationID)
        #expect(model.spaces.isEmpty)

        // Only explicit dismissal/processing removes it.
        inbox.remove(invitationID)
        #expect(inbox.pending.isEmpty)

        let closeTask = model.invalidate(accountChanged: false)
        await closeTask.value
    }
}
