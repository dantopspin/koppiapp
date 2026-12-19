@preconcurrency import CloudKit
import Foundation

/// Conservative v1: rebuild complete known server versions on each explicit
/// refresh. No query on encrypted fields and no cursor committed across pages.
/// A partial fetch or unknown type is never a complete financial snapshot.
enum FamilyCloudZoneReader {
    static func zoneID(for binding: FamilyZoneBinding) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: FamilyCloudRecordCodec.zoneName(spaceID: binding.spaceID),
                        ownerName: binding.database == .ownerPrivate ? CKCurrentUserDefaultName : binding.ownerRecordName)
    }

    static func read(database: CKDatabase, binding: FamilyZoneBinding, allowDeletedShare: Bool = false) async throws -> FamilyServerSnapshot {
        try binding.validate(spaceID: binding.spaceID)
        guard (binding.database == .ownerPrivate && database.databaseScope == .private) ||
              (binding.database == .participantShared && database.databaseScope == .shared) else {
            throw FamilyCloudTransportError.wrongDatabase
        }
        let zone = zoneID(for: binding)
        var token: CKServerChangeToken?
        var entries: [FamilyRecordKey: FamilyServerRecord] = [:]
        var more = true
        var pages = 0
        while more {
            try Task.checkCancellation()
            pages += 1
            guard pages <= 1_000 else { throw FamilyCloudTransportError.incompleteRemote }
            let page = try await database.recordZoneChanges(inZoneWith: zone, since: token, resultsLimit: 200)
            // Family records are never physically deleted. A physical deletion
            // (even of an unknown ID) demands explicit investigation.
            guard page.deletions.allSatisfy({ deletion in
                allowDeletedShare && binding.database == .ownerPrivate &&
                deletion.recordID == CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
            }) else { throw FamilyCloudTransportError.unexpectedRecord }
            for (id, result) in page.modificationResultsByID {
                let record = try result.get().record
                guard id == record.recordID, id.zoneID == zone else {
                    throw FamilyCloudTransportError.unexpectedRecord
                }
                if record is CKShare {
                    guard id.recordName == CKRecordNameZoneWideShare else {
                        throw FamilyCloudTransportError.unexpectedRecord
                    }
                    continue
                }
                let decoded = try FamilyCloudRecordCodec.decode(record, spaceID: binding.spaceID, zoneID: zone)
                entries[decoded.value.key] = FamilyServerRecord(value: decoded.value, systemFields: decoded.systemFields)
            }
            guard entries.count <= 50_000 else { throw FamilyCloudTransportError.incompleteRemote }
            token = page.changeToken
            more = page.moreComing
        }
        return try FamilyServerSnapshot(binding: binding, entries: Array(entries.values))
    }
}
