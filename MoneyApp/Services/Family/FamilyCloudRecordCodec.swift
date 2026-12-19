@preconcurrency import CloudKit
import Foundation

/// New zone and record type; does not alter the dormant Personal/SharedPlan
/// schema. All financial fields live in a newly introduced encrypted value.
enum FamilyCloudRecordCodec {
    static let recordType = "KoppiFamilyRecordV1"
    static let payloadKey = "encryptedPayloadV1"
    // New encrypted field on the plan only. v2 financial payloads require
    // this guard; v1 payloads are rejected rather than treated as new data.
    static let ledgerHeadKey = "encryptedLedgerHeadV2"
    static let maxPayloadBytes = FamilyBatchBudget.maxRecordPayloadBytes

    static func zoneName(spaceID: UUID) -> String {
        "KoppiFamily-v1-\(spaceID.uuidString.lowercased())"
    }

    enum MappingError: Error, Equatable {
        case wrongZone
        case wrongRecord
        case missingPayload
        case oversizedPayload
        case corruptedSystemFields
        case invalidLedgerHead
    }

    struct Decoded: Sendable {
        let value: FamilyRecord
        let systemFields: Data
        let ledgerHead: UUID?
        // Server-provided identity only. It must not be injected into
        // Payment.addedBy (legacy placeholder semantics).
        let creatorRecordName: String?
        let lastModifierRecordName: String?
    }

    /// Preserve the last acknowledged CloudKit system fields, including the
    /// change tag. Do not recreate an existing record with a fresh change tag
    /// after a conflict or a failed archive decode.
    static func encode(
        _ value: FamilyRecord,
        zoneID: CKRecordZone.ID,
        systemFields: Data? = nil,
        ledgerHead: UUID? = nil
    ) throws -> CKRecord {
        try value.validate(in: value.spaceID)
        guard (value.key == .plan) == (ledgerHead != nil) else { throw MappingError.invalidLedgerHead }
        guard zoneID.zoneName == zoneName(spaceID: value.spaceID) else { throw MappingError.wrongZone }
        let recordID = CKRecord.ID(recordName: value.key.recordName, zoneID: zoneID)
        let record: CKRecord
        if let systemFields {
            do {
                let decoder = try NSKeyedUnarchiver(forReadingFrom: systemFields)
                decoder.requiresSecureCoding = true
                defer { decoder.finishDecoding() }
                guard let decoded = CKRecord(coder: decoder) else { throw MappingError.corruptedSystemFields }
                guard decoded.recordID == recordID, decoded.recordType == recordType else {
                    throw MappingError.wrongRecord
                }
                record = decoded
            } catch let error as MappingError { throw error }
            catch { throw MappingError.corruptedSystemFields }
        } else {
            record = CKRecord(recordType: recordType, recordID: recordID)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(value)
        guard payload.count <= maxPayloadBytes else { throw MappingError.oversizedPayload }
        record.encryptedValues[payloadKey] = payload as NSData
        if let ledgerHead {
            record.encryptedValues[ledgerHeadKey] = ledgerHead.uuidString.lowercased() as NSString
        }
        return record
    }

    static func decode(_ record: CKRecord, spaceID: UUID, zoneID: CKRecordZone.ID) throws -> Decoded {
        guard zoneID.zoneName == zoneName(spaceID: spaceID) else { throw MappingError.wrongZone }
        guard record.recordType == recordType, record.recordID.zoneID == zoneID else {
            throw MappingError.wrongRecord
        }
        guard let payload = record.encryptedValues[payloadKey] as? Data else { throw MappingError.missingPayload }
        guard payload.count <= maxPayloadBytes else { throw MappingError.oversizedPayload }
        let value = try JSONDecoder().decode(FamilyRecord.self, from: payload)
        try value.validate(in: spaceID)
        guard record.recordID.recordName == value.key.recordName else { throw MappingError.wrongRecord }
        let ledgerHead: UUID?
        if value.key == .plan {
            guard let raw = record.encryptedValues[ledgerHeadKey] as? String,
                  let id = UUID(uuidString: raw), id.uuidString.lowercased() == raw else {
                throw MappingError.invalidLedgerHead
            }
            ledgerHead = id
        } else {
            guard record.encryptedValues[ledgerHeadKey] == nil else { throw MappingError.invalidLedgerHead }
            ledgerHead = nil
        }
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return Decoded(value: value, systemFields: archiver.encodedData, ledgerHead: ledgerHead,
                       creatorRecordName: record.creatorUserRecordID?.recordName,
                       lastModifierRecordName: record.lastModifiedUserRecordID?.recordName)
    }
}
