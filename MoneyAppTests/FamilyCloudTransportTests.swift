@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilyCloudTransportTests {
    @Test func retryHonorsServerMinimumAndCapsLocalDelay() {
        #expect(FamilyCloudRetryPolicy.action(code: .networkFailure, failures: 0, jitter: 0) == .retry(after: 1))
        #expect(FamilyCloudRetryPolicy.action(code: .requestRateLimited, failures: 99, retryAfter: 900) == .retry(after: 900))
        #expect(FamilyCloudRetryPolicy.action(code: .networkUnavailable, failures: Int.max, jitter: 1) == .retry(after: 300))
        #expect(FamilyCloudRetryPolicy.action(code: .zoneBusy, failures: -1, retryAfter: -10, jitter: 0) == .retry(after: 1))
        #expect(FamilyCloudRetryPolicy.action(code: .serverResponseLost, failures: 1, jitter: 0) == .retry(after: 2))
    }

    @Test func conflictAndRevocationAreNotBlindRetries() {
        #expect(FamilyCloudRetryPolicy.action(code: .serverRecordChanged, failures: 0) == .reconcile)
        #expect(FamilyCloudRetryPolicy.action(code: .partialFailure, failures: 0) == .reconcile)
        #expect(FamilyCloudRetryPolicy.action(code: .permissionFailure, failures: 0) == .reauthorize)
        #expect(FamilyCloudRetryPolicy.action(code: .zoneNotFound, failures: 0) == .reauthorize)
        #expect(FamilyCloudRetryPolicy.action(code: .limitExceeded, failures: 0) == .needsAttention)
    }

    @Test func ownerAndParticipantUseSameZoneNameAndDifferentOwnerIDs() throws {
        let spaceID = UUID()
        let owner = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: "owner-account")
        let participant = FamilyZoneBinding(spaceID: spaceID, database: .participantShared, ownerRecordName: "owner-account")
        let ownerZone = FamilyCloudZoneReader.zoneID(for: owner)
        let participantZone = FamilyCloudZoneReader.zoneID(for: participant)
        #expect(ownerZone.zoneName == participantZone.zoneName)
        #expect(ownerZone.ownerName == CKCurrentUserDefaultName)
        #expect(participantZone.ownerName == "owner-account")
    }

    @Test func cursorNamespacesSeparateAccountsAndDatabases() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let guest = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "guest")
        let a = try FamilyCloudEngineStateStore(accountBinding: owner.storageBinding, containerID: "iCloud.test", database: .ownerPrivate, root: root)
        let b = try FamilyCloudEngineStateStore(accountBinding: owner.storageBinding, containerID: "iCloud.test", database: .participantShared, root: root)
        let c = try FamilyCloudEngineStateStore(accountBinding: guest.storageBinding, containerID: "iCloud.test", database: .ownerPrivate, root: root)
        #expect(Set([a.fileURL, b.fileURL, c.fileURL]).count == 3)
        #expect(try a.load() == nil)
        try FileManager.default.createDirectory(at: a.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("corrupted".utf8).write(to: a.fileURL)
        #expect(throws: (any Error).self) { try a.load() }
        #expect(try b.load() == nil)
        #expect(try c.load() == nil)
    }

    @Test func engineAndScheduleStoresIsolateDistinctContainerIDs() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let binding = FamilyZoneBinding(spaceID: scope.spaceID, database: .ownerPrivate, ownerRecordName: "owner")

        let devEngine = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding, containerID: "iCloud.com.koppi.dev", database: .ownerPrivate, root: root)
        let prodEngine = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding, containerID: "iCloud.com.koppi.prod", database: .ownerPrivate, root: root)
        #expect(devEngine.fileURL != prodEngine.fileURL)

        let devScheduleStore = FamilySyncScheduleStore(scope: scope, containerID: "iCloud.com.koppi.dev", binding: binding, root: root)
        let prodScheduleStore = FamilySyncScheduleStore(scope: scope, containerID: "iCloud.com.koppi.prod", binding: binding, root: root)
        #expect(devScheduleStore.fileURL != prodScheduleStore.fileURL)

        var devSchedule = FamilySyncSchedule()
        devSchedule.failed(FamilyCloudTransportError.accountUnavailable, now: Date(timeIntervalSince1970: 1_800_000_000), jitter: 0)
        try devScheduleStore.save(devSchedule)

        var prodSchedule = FamilySyncSchedule()
        prodSchedule.succeeded(now: Date(timeIntervalSince1970: 1_800_000_100))
        try prodScheduleStore.save(prodSchedule)

        #expect(try devScheduleStore.load().status == .authorizationRequired)
        #expect(try prodScheduleStore.load().status == .idle)
    }

    @Test func corruptEngineStateRecoversToNilAndQuarantinesCorruptFile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let store = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding, containerID: "iCloud.test", database: .ownerPrivate, root: root)
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-valid-json".utf8).write(to: store.fileURL)

        #expect(throws: (any Error).self) { try store.load() }
        #expect(store.loadRecoveringCorruption() == nil)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: store.fileURL.deletingLastPathComponent().path)
        #expect(siblings.contains { $0.hasPrefix(store.fileURL.lastPathComponent + ".corrupt-") })
        #expect(try store.load() == nil)
    }
}
