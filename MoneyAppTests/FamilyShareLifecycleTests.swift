@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct FamilyShareLifecycleTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "KoppiProvision-" + UUID().uuidString)
    }

    @Test func provisioningIdentityAndInputsSurviveRestart() throws {
        let folder = root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner-account")
        let store = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.test", root: folder)
        let created = try store.create(currencyCode: "KZT", now: Date(timeIntervalSince1970: 1_800_000_000),
                                       calendar: Calendar(identifier: .gregorian))
        #expect(created.phase == .preparing)
        let restarted = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.test", root: folder)
        #expect(try restarted.load() == created)
        #expect(try restarted.list() == [created])
        #expect(!FileManager.default.fileExists(atPath: scope.ledgerDirectory(in: folder).path()))
        #expect(throws: FamilyShareLifecycleError.existingSpace) {
            try restarted.create(currencyCode: "USD", now: Date(), calendar: .current)
        }
    }

    @Test func stopCannotReturnToPreparingAndStaleIntentCannotOverwrite() throws {
        let folder = root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: "owner")
        let store = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.test", root: folder)
        let intent = try store.create(currencyCode: "USD", now: Date(timeIntervalSince1970: 1_800_000_000),
                                      calendar: Calendar(identifier: .gregorian))
        #expect(throws: FamilyShareLifecycleError.invalidProvisioning) { try store.advance(intent, to: .stopped) }
        let ready = try store.advance(intent, to: .ready)
        #expect(throws: FamilyShareLifecycleError.invalidProvisioning) { try store.advance(intent, to: .ready) }
        let stopping = try store.advance(ready, to: .stopping)
        let restarted = try #require(try store.load())
        #expect(restarted == stopping)
        let stopped = try store.advance(restarted, to: .stopped)
        #expect(throws: FamilyShareLifecycleError.invalidProvisioning) { try store.advance(stopped, to: .preparing) }
        #expect(try store.load()?.phase == .stopped)
    }

    @Test func differentAccountsAndContainersCannotReadTheSameIntent() throws {
        let folder = root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID()
        let scope = try FamilySpaceScope(spaceID: id, accountIdentifier: "owner")
        let otherScope = try FamilySpaceScope(spaceID: id, accountIdentifier: "different")
        let store = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.test", root: folder)
        _ = try store.create(currencyCode: "USD", now: Date(), calendar: .current)
        let otherAccount = FamilyOwnerProvisioningStore(scope: otherScope, containerID: "iCloud.test", root: folder)
        let otherContainer = FamilyOwnerProvisioningStore(scope: scope, containerID: "iCloud.other", root: folder)
        #expect(try otherAccount.load() == nil)
        #expect(throws: FamilyShareLifecycleError.invalidProvisioning) { try otherContainer.load() }
    }

    @Test func participantBindingRejectsLegacyOwnAndMalformedZones() throws {
        let id = UUID()
        let name = FamilyCloudRecordCodec.zoneName(spaceID: id)
        let accepted = try FamilyShareMetadataPolicy.participantBinding(
            zoneID: CKRecordZone.ID(zoneName: name, ownerName: "owner"), currentAccount: "guest")
        #expect(accepted.spaceID == id)
        #expect(accepted.ownerRecordName == "owner")
        #expect(accepted.database == .participantShared)
        for invalid in [
            CKRecordZone.ID(zoneName: name, ownerName: "guest"),
            CKRecordZone.ID(zoneName: name, ownerName: CKCurrentUserDefaultName),
            CKRecordZone.ID(zoneName: "SharedPlan", ownerName: "owner"),
            CKRecordZone.ID(zoneName: "KoppiFamily-v1-not-a-uuid", ownerName: "owner")
        ] {
            #expect(throws: FamilyShareLifecycleError.invalidInvitation) {
                try FamilyShareMetadataPolicy.participantBinding(zoneID: invalid, currentAccount: "guest")
            }
        }
    }
}
