@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilyAccessAndScheduleTests {
    @Test func offlineLeaseDoesNotAuthorizeViewerWritesOrColdOnlineAccess() {
        let now = ContinuousClock().now
        let editor = FamilyOfflineAccessLease(role: .editor, verifiedAt: now)
        let viewer = FamilyOfflineAccessLease(role: .viewer, verifiedAt: now)
        #expect(editor.permitsWrite(now: now, offline: true))
        #expect(!editor.permitsRead(now: now, offline: false))
        #expect(viewer.permitsRead(now: now, offline: true))
        #expect(!viewer.permitsWrite(now: now, offline: true))
        #expect(!editor.permitsRead(now: now.advanced(by: .seconds(86_400)), offline: true))
        #expect(!editor.permitsRead(now: now.advanced(by: .seconds(-1)), offline: true))
    }

    @Test func quarantineSurvivesRelaunchWithoutDestroyingLedgerEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "guest")
        let binding = FamilyZoneBinding(spaceID: scope.spaceID, database: .participantShared, ownerRecordName: "owner")
        let q = FamilyMembershipQuarantine(scope: scope, containerID: "iCloud.test", root: root)
        let ledger = scope.ledgerDirectory(in: root)
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        let evidence = ledger.appending(path: "evidence")
        try Data([1, 2, 3]).write(to: evidence)
        #expect(try !q.isQuarantined(binding))
        try q.mark(binding)
        let reopened = FamilyMembershipQuarantine(scope: scope, containerID: "iCloud.test", root: root)
        #expect(try reopened.isQuarantined(binding))
        #expect(try Data(contentsOf: evidence) == Data([1, 2, 3]))
        let other = FamilyMembershipQuarantine(scope: scope, containerID: "iCloud.other", root: root)
        #expect(throws: FamilyCloudTransportError.accessDenied) { try other.isQuarantined(binding) }
    }

    @Test func retryDeadlineSurvivesRestartAndCannotBeBypassedByManualTrigger() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let binding = FamilyZoneBinding(spaceID: scope.spaceID, database: .ownerPrivate, ownerRecordName: "owner")
        let store = FamilySyncScheduleStore(scope: scope, containerID: "iCloud.test", binding: binding, root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = try store.load()
        schedule.failed(FamilyCloudTransportError.cloudFailure(code: CKError.Code.requestRateLimited.rawValue, retryAfter: 900),
                        now: now, jitter: 0)
        try store.save(schedule)
        let loaded = try store.load()
        #expect(loaded.nextAttempt == now.addingTimeInterval(900))
        #expect(!loaded.due(at: now.addingTimeInterval(899), explicitRetry: true, authorizationTrigger: true))
        #expect(loaded.due(at: now.addingTimeInterval(900), explicitRetry: false, authorizationTrigger: false))
    }

    @Test func revocationAndUnknownFailuresNeverBecomeAutomaticRetries() {
        var schedule = FamilySyncSchedule()
        let now = Date()
        schedule.failed(FamilyCloudTransportError.membershipRevoked, now: now, jitter: 0)
        #expect(schedule.status == .revoked)
        #expect(!schedule.due(at: now, explicitRetry: true, authorizationTrigger: true))
        schedule.failed(FamilyCloudTransportError.unexpectedRecord, now: now, jitter: 0)
        #expect(schedule.status == .needsAttention)
        #expect(!schedule.due(at: now, explicitRetry: false, authorizationTrigger: true))
        schedule.failed(FamilyCloudTransportError.accountUnavailable, now: now, jitter: 0)
        #expect(schedule.status == .authorizationRequired)
        #expect(schedule.due(at: now, explicitRetry: false, authorizationTrigger: true))
    }

    @Test func restoredStoppedOwnerJournalCannotRestartCreation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let store = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.test", root: root)
        let intent = try store.adoptRestored(currencyCode: "USD", now: Date(), archive: true)
        #expect(intent.phase == .stopped)
        #expect(try store.load()?.phase == .stopped)
        #expect(throws: FamilyShareLifecycleError.invalidProvisioning) {
            try store.advance(intent, to: .preparing)
        }
    }

    @Test func quarantineUsesUntilFirstUserAuthenticationProtection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "guest")
        let binding = FamilyZoneBinding(spaceID: scope.spaceID, database: .participantShared, ownerRecordName: "owner")
        let quarantine = FamilyMembershipQuarantine(scope: scope, containerID: "iCloud.test", root: root)
        #expect(FamilyMembershipQuarantine.writeOptions == [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try quarantine.mark(binding)
        #expect(FileManager.default.fileExists(atPath: quarantine.fileURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: quarantine.fileURL.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            #expect(protection == .completeUntilFirstUserAuthentication)
        }
    }

    @Test func syncEventHubPreservesCriticalAuthAndRevocationEventsUnderBurst() async {
        let hub = FamilySyncEventHub(informationalCapacity: 64)
        let stream = hub.makeStream()
        let spaceA = FamilyZoneBinding(spaceID: UUID(), database: .participantShared, ownerRecordName: "owner-a")
        let spaceB = FamilyZoneBinding(spaceID: UUID(), database: .ownerPrivate, ownerRecordName: "owner-b")

        for _ in 0..<10 {
            await hub.yield(.init(binding: spaceB, status: .refreshing))
        }
        await hub.yield(.init(binding: spaceA, status: .revoked))
        for _ in 0..<50 {
            await hub.yield(.init(binding: spaceB, status: .current))
        }
        await hub.yield(.init(binding: spaceB, status: .reauthorizationRequired))
        for _ in 0..<80 {
            await hub.yield(.init(binding: spaceB, status: .waiting))
        }
        await hub.finish()

        var received: [FamilyAutomaticSync.Event] = []
        for await event in stream {
            received.append(event)
        }
        #expect(received.contains(.init(binding: spaceA, status: .revoked)))
        #expect(received.contains(.init(binding: spaceB, status: .reauthorizationRequired)))
        let nonCriticalCount = received.filter { !$0.status.isCritical }.count
        #expect(nonCriticalCount <= 64)
    }
}
