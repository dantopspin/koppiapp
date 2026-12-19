@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

// MARK: - Deterministic Barrier Transport

private actor BarrierCloudServer {
    private var records: [FamilyRecordKey: FamilyServerRecord] = [:]
    private var nextTag: UInt64 = 1

    func readZone(binding: FamilyZoneBinding) throws -> FamilyServerSnapshot {
        try FamilyServerSnapshot(binding: binding, entries: Array(records.values))
    }

    func commit(_ attempt: FamilyUploadAttempt) throws -> [FamilyServerRecord] {
        for item in attempt.items {
            if let existing = records[item.value.key] {
                guard item.previousSystemFields == existing.systemFields else {
                    throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
                }
            } else {
                guard item.previousSystemFields == nil else {
                    throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
                }
            }
        }
        var saved: [FamilyServerRecord] = []
        for item in attempt.items {
            var bigEndian = nextTag.bigEndian
            nextTag += 1
            let tag = Data(bytes: &bigEndian, count: MemoryLayout<UInt64>.size)
            let entry = FamilyServerRecord(
                value: item.value,
                systemFields: tag,
                ledgerHead: item.value.key == .plan ? attempt.id : nil
            )
            records[item.value.key] = entry
            saved.append(entry)
        }
        return saved
    }
}

private actor BarrierEngineTransport: FamilyCloudEngineTransport {
    private let server: BarrierCloudServer
    private var invalidated = false
    private var pauseNextSend = false
    private var sendPausedContinuation: CheckedContinuation<Void, Never>?
    private var sendEnteredContinuation: CheckedContinuation<Void, Never>?
    private(set) var sendCount = 0
    private(set) var activeSends = 0
    private(set) var maxConcurrentSends = 0

    init(server: BarrierCloudServer) {
        self.server = server
    }

    func armSendBarrier() {
        pauseNextSend = true
    }

    func waitForSendEntry() async {
        if sendPausedContinuation != nil { return }
        await withCheckedContinuation { continuation in
            sendEnteredContinuation = continuation
        }
    }

    func releaseSendBarrier() {
        sendPausedContinuation?.resume()
        sendPausedContinuation = nil
    }

    func isInvalidated() async -> Bool { invalidated }

    func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord] {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        sendCount += 1
        activeSends += 1
        maxConcurrentSends = max(maxConcurrentSends, activeSends)
        defer { activeSends -= 1 }

        if pauseNextSend {
            pauseNextSend = false
            await withCheckedContinuation { continuation in
                sendPausedContinuation = continuation
                sendEnteredContinuation?.resume()
                sendEnteredContinuation = nil
            }
        }
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        return try await server.commit(attempt)
    }

    func persistAfterFinancialCommit() async throws {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
    }

    func close() async {
        invalidated = true
        releaseSendBarrier()
    }
}

// MARK: - Stress Fixture

private enum StressFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let calendar = Calendar(identifier: .gregorian)
    static let containerID = "iCloud.com.dantopspin.moneyapp.stress"
    static let ownerAccount = "stress-owner"

    static func tempRoot(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "koppi-stress-\(tag)-\(UUID().uuidString)")
    }

    static func makeOwnerSession(root: URL) async throws -> (
        spaceID: UUID,
        binding: FamilyZoneBinding,
        server: BarrierCloudServer,
        engine: BarrierEngineTransport,
        session: FamilyCloudSession,
        view: FamilyCloudSession.View,
        card: Card
    ) {
        let spaceID = UUID()
        let binding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: ownerAccount)
        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: ownerAccount)
        let provisioning = FamilyOwnerProvisioningStore(scope: scope, containerID: containerID, root: root)
        let preparing = try provisioning.create(currencyCode: "USD", now: now, calendar: calendar)
        _ = try provisioning.advance(preparing, to: .ready)

        let storage = FamilyLedgerStorage(scope: scope, root: root)
        let empty = try await storage.createEmpty(currencyCode: "USD", now: now, calendar: calendar)
        let card = Card(name: "Stress Card", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        var seeded = empty.snapshot
        seeded.cards = [card]
        let committed = try await storage.commit(seeded, expecting: empty.revision)
        let emptyServer = try FamilyServerSnapshot(binding: binding, entries: [])
        _ = try await storage.startOwnerSync(emptyServer: emptyServer, expecting: committed.revision)
        await storage.close()

        let server = BarrierCloudServer()
        let engine = BarrierEngineTransport(server: server)
        let hooks = FamilyCloudSessionTransportHooks(
            containerID: containerID,
            userRecordName: { ownerAccount },
            authorizeShare: { _ in .owner },
            readZone: { b, _ in try await server.readZone(binding: b) }
        )
        let session = FamilyCloudSession(
            accountID: ownerAccount,
            root: root,
            familyPermission: { true },
            privateEngine: engine,
            sharedEngine: engine,
            hooks: hooks
        )
        _ = try await session.openAuthorized(binding: binding)
        let view = try await session.sync(binding: binding)
        return (spaceID, binding, server, engine, session, view, card)
    }
}

// MARK: - Deterministic Actor-Reentrancy Stress Tests

struct FamilyReentrancyStressTests {
    @Test func localCommitDuringSuspendedUploadPreservesBothMutations() async throws {
        // Part A: FamilyCloudSession serializes competing commit() during a suspended sync() with `.busy`
        // so the in-flight upload is never corrupted or dropped.
        let rootA = StressFixture.tempRoot("commit-session")
        defer { try? FileManager.default.removeItem(at: rootA) }
        let env = try await StressFixture.makeOwnerSession(root: rootA)

        let p1 = Payment(amount: Money(minorUnits: 500, currencyCode: "USD"), category: .groceries, cardID: env.card.id, note: "In-flight P1", date: StressFixture.now)
        var snap1 = env.view.ledger.snapshot
        snap1.payments.append(p1)
        let committed1 = try await env.session.commit(snap1, expecting: env.view.ledger.revision, binding: env.binding)

        await env.engine.armSendBarrier()
        let inFlightSync = Task { try await env.session.sync(binding: env.binding) }
        await env.engine.waitForSendEntry()

        // Competing commit while sync is suspended must cleanly fail with `.busy`.
        let p2 = Payment(amount: Money(minorUnits: 700, currencyCode: "USD"), category: .transport, cardID: env.card.id, note: "Queued P2", date: StressFixture.now)
        var snap2 = committed1.ledger.snapshot
        snap2.payments.append(p2)
        await #expect(throws: FamilyCloudTransportError.busy) {
            _ = try await env.session.commit(snap2, expecting: committed1.ledger.revision, binding: env.binding)
        }

        await env.engine.releaseSendBarrier()
        let synced1 = try await inFlightSync.value
        #expect(synced1.ledger.checkpoint?.pendingCount == 0)
        #expect(synced1.ledger.snapshot.payments.contains(p1))
        await env.session.close()

        // Part B: At the durable FamilyLedgerStorage layer, a local commit made while an upload attempt
        // is in flight survives acknowledgement of the in-flight attempt and stays queued (pendingCount == 1).
        let rootB = StressFixture.tempRoot("commit-storage")
        defer { try? FileManager.default.removeItem(at: rootB) }
        let spaceID = UUID()
        let scope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: StressFixture.ownerAccount)
        let storage = FamilyLedgerStorage(scope: scope, root: rootB)
        let bindingB = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: StressFixture.ownerAccount)
        let empty = try await storage.createEmpty(currencyCode: "USD", now: StressFixture.now, calendar: StressFixture.calendar)
        var baseSnap = empty.snapshot
        baseSnap.cards = [env.card]
        baseSnap.payments = [p1]
        let committedB = try await storage.commit(baseSnap, expecting: empty.revision)
        let staged1 = try await storage.startOwnerSync(emptyServer: try FamilyServerSnapshot(binding: bindingB, entries: []), expecting: committedB.revision)
        let prepared = try #require(try await storage.prepareUpload(expecting: staged1.revision))

        // Commit p2 locally while `prepared.attempt` is suspended in flight.
        var nextSnap = prepared.opened.snapshot
        nextSnap.payments.append(p2)
        let staged2 = try await storage.commit(nextSnap, expecting: prepared.opened.revision)
        #expect(staged2.checkpoint?.inFlight == prepared.attempt)

        // Release acknowledgement for `prepared.attempt`: p1 lands in base, p2 remains pending.
        let saved = prepared.attempt.items.map { item in
            FamilyServerRecord(value: item.value, systemFields: Data([9]), ledgerHead: item.value.key == FamilyRecordKey.plan ? prepared.attempt.id : nil)
        }
        let acked = try await storage.acknowledgeUpload(attemptID: prepared.attempt.id, saved: saved)
        #expect(acked.checkpoint?.inFlight == nil)
        #expect(acked.checkpoint?.pendingCount == 1)
        #expect(acked.snapshot.payments.contains(p1))
        #expect(acked.snapshot.payments.contains(p2))
        await storage.close()
    }

    @Test func concurrentSyncConnectivityFlapsAndAccountCloseShutDownCleanly() async throws {
        let root = StressFixture.tempRoot("close-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = try await StressFixture.makeOwnerSession(root: root)
        let driver = FamilyAutomaticSync(session: env.session, debounceDuration: .milliseconds(5))
        await driver.connectivityChanged(true)

        let payment = Payment(amount: Money(minorUnits: 1_100, currencyCode: "USD"), category: .bills, cardID: env.card.id, note: "Close race", date: StressFixture.now)
        var snap = env.view.ledger.snapshot
        snap.payments.append(payment)
        _ = try await env.session.commit(snap, expecting: env.view.ledger.revision, binding: env.binding)

        let sendsBefore = await env.engine.sendCount
        await env.engine.armSendBarrier()
        let activeSync = Task { try await env.session.sync(binding: env.binding) }
        await env.engine.waitForSendEntry()

        // While sync is suspended inside transport, fire overlapping sync, connectivity flaps, and accountChanged/close.
        let competingSync = Task { try await env.session.sync(binding: env.binding) }
        let flap1 = Task { await driver.connectivityChanged(false) }
        let flap2 = Task { await driver.connectivityChanged(true) }
        let closeTask = Task { await driver.accountChanged() }

        // Competing sync must fail with `.busy` or `.closed` (never issuing a duplicate upload).
        do {
            _ = try await competingSync.value
            Issue.record("Competing sync should not succeed concurrently")
        } catch let error as FamilyCloudTransportError {
            #expect(error == .busy || error == .closed)
        }

        await flap1.value
        await flap2.value
        await closeTask.value
        // `close()` released the transport barrier; activeSync must terminate cleanly with `.closed`.
        await #expect(throws: FamilyCloudTransportError.closed) {
            _ = try await activeSync.value
        }

        // Zero duplicate uploads occurred.
        #expect(await env.engine.sendCount == sendsBefore + 1)

        // Event stream terminates cleanly with `.accountClosed`.
        var events: [FamilyAutomaticSync.Event] = []
        for await event in driver.events { events.append(event) }
        #expect(events.last == .init(binding: nil, status: .accountClosed))

        // Disk checkpoint remains intact and readable on next session (no corruption, payment preserved).
        let scope = try FamilySpaceScope(spaceID: env.spaceID, accountIdentifier: StressFixture.ownerAccount)
        let reopened = FamilyLedgerStorage(scope: scope, root: root)
        let recovered = try await reopened.openExisting()
        #expect(recovered.snapshot.payments.contains(payment))
        await reopened.close()
    }

    @Test func rapidTaskGroupContentionPreservesCheckpointIntegrityAndConverges() async throws {
        let root = StressFixture.tempRoot("taskgroup")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = try await StressFixture.makeOwnerSession(root: root)
        let driver = FamilyAutomaticSync(session: env.session, debounceDuration: .milliseconds(5))
        await driver.connectivityChanged(true)

        // Stage 3 local payments before unleashing contention burst.
        var snap = env.view.ledger.snapshot
        var stagedPayments: [Payment] = []
        for i in 1...3 {
            let p = Payment(amount: Money(minorUnits: i * 250, currencyCode: "USD"), category: .groceries, cardID: env.card.id, note: "Burst-\(i)", date: StressFixture.now)
            stagedPayments.append(p)
            snap.payments.append(p)
        }
        _ = try await env.session.commit(snap, expecting: env.view.ledger.revision, binding: env.binding)

        // Fire 24 overlapping calls across FamilyAutomaticSync and FamilyCloudSession in parallel.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    switch i % 4 {
                    case 0:
                        await driver.request(.localMutation)
                    case 1:
                        await driver.backgroundPass()
                    case 2:
                        _ = try? await env.session.sync(binding: env.binding)
                    default:
                        _ = await env.session.registeredBindings()
                        await driver.request(.foreground)
                    }
                }
            }
        }

        // One final deterministic sync guarantees convergence after any transient `.busy` rejections.
        let finalView = try await env.session.sync(binding: env.binding)
        #expect(await env.engine.maxConcurrentSends <= 1)
        #expect(finalView.ledger.checkpoint?.pendingCount == 0)
        #expect(finalView.ledger.checkpoint?.inFlight == nil)
        #expect(finalView.ledger.checkpoint?.blocked == nil)
        for p in stagedPayments {
            #expect(finalView.ledger.snapshot.payments.filter { $0.id == p.id }.count == 1)
        }

        // Verify server snapshot and persisted `family-ledger-v1.json` match cleanly with zero duplicates.
        let serverSnapshot = try await env.server.readZone(binding: env.binding)
        let decodedServer = try FamilyRecordCodec.snapshot(from: serverSnapshot.records)
        #expect(Set(decodedServer.payments) == Set(finalView.ledger.snapshot.payments))

        await driver.accountChanged()
        let scope = try FamilySpaceScope(spaceID: env.spaceID, accountIdentifier: StressFixture.ownerAccount)
        let reopened = FamilyLedgerStorage(scope: scope, root: root)
        let onDisk = try await reopened.openExisting()
        #expect(Set(onDisk.snapshot.payments) == Set(finalView.ledger.snapshot.payments))
        #expect(onDisk.checkpoint?.pendingCount == 0)
        await reopened.close()
    }
}
