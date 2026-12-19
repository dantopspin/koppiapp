@preconcurrency import CloudKit
import Foundation

/// Pure identity checks shared by invitation delivery and zone discovery.
enum FamilyShareMetadataPolicy {
    static func participantBinding(zoneID: CKRecordZone.ID, currentAccount: String) throws -> FamilyZoneBinding {
        let prefix = "KoppiFamily-v1-"
        guard zoneID.zoneName.hasPrefix(prefix),
              let spaceID = UUID(uuidString: String(zoneID.zoneName.dropFirst(prefix.count))),
              zoneID.zoneName == FamilyCloudRecordCodec.zoneName(spaceID: spaceID),
              !zoneID.ownerName.isEmpty, zoneID.ownerName != CKCurrentUserDefaultName,
              zoneID.ownerName != currentAccount else { throw FamilyShareLifecycleError.invalidInvitation }
        return FamilyZoneBinding(spaceID: spaceID, database: .participantShared, ownerRecordName: zoneID.ownerName)
    }

    static func binding(metadata: CKShare.Metadata, containerID: String, currentAccount: String) throws -> FamilyZoneBinding {
        let share = metadata.share
        guard metadata.containerIdentifier == containerID,
              share.recordID.recordName == CKRecordNameZoneWideShare,
              share.publicPermission == .none, metadata.participantRole == .privateUser,
              metadata.participantStatus == .pending || metadata.participantStatus == .accepted,
              metadata.participantPermission == .readOnly || metadata.participantPermission == .readWrite
        else { throw FamilyShareLifecycleError.invalidInvitation }
        let binding = try participantBinding(zoneID: share.recordID.zoneID, currentAccount: currentAccount)
        guard metadata.ownerIdentity.userRecordID?.recordName == binding.ownerRecordName else {
            throw FamilyShareLifecycleError.invalidInvitation
        }
        return binding
    }
}
