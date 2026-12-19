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

    /// A point lookup before and after the full paginated read fences against
    /// concurrent guarded writes. Compare actual CK change tags, not dates or
    /// potentially noncanonical bytes of a system-field archive.
    private struct ObservedPlan: Equatable {
        let value: FamilyRecord
        let head: UUID
        let changeTag: String
    }

    private static func observedPlan(_ record: CKRecord, decoded: FamilyCloudRecordCodec.Decoded) throws -> ObservedPlan {
        guard decoded.value.key == .plan, let head = decoded.ledgerHead,
              let tag = record.recordChangeTag else { throw FamilyCloudTransportError.incompleteRemote }
        return ObservedPlan(value: decoded.value, head: head, changeTag: tag)
    }

    private static func readPlan(database: CKDatabase, binding: FamilyZoneBinding, zone: CKRecordZone.ID) async throws -> ObservedPlan? {
        let id = CKRecord.ID(recordName: FamilyRecordKey.plan.recordName, zoneID: zone)
        do {
            let record = try await database.record(for: id)
            let decoded = try FamilyCloudRecordCodec.decode(record, spaceID: binding.spaceID, zoneID: zone)
            return try observedPlan(record, decoded: decoded)
        } catch let error as CKError where error.code == .unknownItem { return nil }
    }

    static func read(database: CKDatabase, binding: FamilyZoneBinding, allowDeletedShare: Bool = false) async throws -> FamilyServerSnapshot {
        try binding.validate(spaceID: binding.spaceID)
        guard (binding.database == .ownerPrivate && database.databaseScope == .private) ||
              (binding.database == .participantShared && database.databaseScope == .shared) else {
            throw FamilyCloudTransportError.wrongDatabase
        }
        let zone = zoneID(for: binding)
        let before = try await readPlan(database: database, binding: binding, zone: zone)
        var enumeratedPlan: ObservedPlan?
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
                if decoded.value.key == .plan {
                    // As with other keys, retain the last version in ordered
                    // change-token pages. The final observed plan must match
                    // both point lookups or the entire read is rejected.
                    enumeratedPlan = try observedPlan(record, decoded: decoded)
                }
                entries[decoded.value.key] = FamilyServerRecord(value: decoded.value,
                    systemFields: decoded.systemFields, ledgerHead: decoded.ledgerHead)
            }
            guard entries.count <= 50_000 else { throw FamilyCloudTransportError.incompleteRemote }
            token = page.changeToken
            more = page.moreComing
        }
        let after = try await readPlan(database: database, binding: binding, zone: zone)
        try Task.checkCancellation()
        guard before == after, after == enumeratedPlan,
              after != nil || entries.isEmpty else {
            throw FamilyCloudTransportError.incompleteRemote
        }
        return try FamilyServerSnapshot(binding: binding, entries: Array(entries.values))
    }
}
