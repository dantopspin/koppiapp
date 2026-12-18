@preconcurrency import CloudKit
import Foundation

/// New zone and record type; does not alter the dormant Personal/SharedPlan
/// schema. All financial fields live in a newly introduced encrypted value.
enum FamilyCloudRecordCodec {
    static let recordType = "KoppiFamilyRecordV1"
    static let payloadKey = "encryptedPayloadV1"
    // Deliberate conservative application ceiling, not a CloudKit quota claim.
    static let maxPayloadBytes = 512 * 1024

    static func zoneName(spaceID: UUID) -> String {
        "KoppiFamily-v1-\(spaceID.uuidString.lowercased())"
    }

    enum MappingError: Error, Equatable {
        case wrongZone
        case wrongRecord
        case missingPayload
        case oversizedPayload
        case corruptedSystemFields
    }

    struct Decoded: Sendable {
        let value: FamilyRecord
        let systemFields: Data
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
        systemFields: Data? = nil
    ) throws -> CKRecord {
        try value.validate(in: value.spaceID)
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
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return Decoded(value: value, systemFields: archiver.encodedData,
                       creatorRecordName: record.creatorUserRecordID?.recordName,
                       lastModifierRecordName: record.lastModifiedUserRecordID?.recordName)
    }
}
