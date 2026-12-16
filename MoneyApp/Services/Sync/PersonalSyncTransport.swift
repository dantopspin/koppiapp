@preconcurrency import CloudKit
import Foundation

struct PersonalSyncDelta: Sendable {
    var upserts: [PersonalSyncRecord] = []
    var deletions: [String] = []
    var nextToken: Data? = nil
    var isFullFetch: Bool = false
}

enum PersonalSyncError: LocalizedError, Equatable, Sendable {
    case iCloudUnavailable
    case accountChanged
    case offline
    case newerSchema(Int)
    case corruptedRemoteData
    case cloudError(String)

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            String(localized: "Sign in to iCloud in Settings to sync your ledger privately.")
        case .accountChanged:
            String(localized: "Your iCloud account changed. Re-link sync to continue using the new account without mixing data.")
        case .offline:
            String(localized: "Offline. Changes stay saved on this device and will sync when you reconnect.")
        case .newerSchema(let version):
            String(localized: "iCloud contains data from a newer version of Koppi (v\(version)). Update Koppi to sync.")
        case .corruptedRemoteData:
            String(localized: "Could not verify remote iCloud records. Local data was kept unchanged.")
        case .cloudError(let message):
            message
        }
    }
}

/// Transport boundary so CloudKit sync logic is 100% unit-testable without network calls.
protocol PersonalSyncTransport: Sendable {
    func accountIdentifier() async throws -> String
    func ensureZone() async throws
    func fetchChanges(since token: Data?) async throws -> PersonalSyncDelta
    func push(upserts: [PersonalSyncRecord], deletions: [String]) async throws
    func deleteZone() async throws
}

/// Production private CloudKit transport using a dedicated `PersonalLedger` zone
/// in the user's private database. Never shared and completely isolated from `SharedPlan`.
final class CloudKitPersonalSyncTransport: PersonalSyncTransport, @unchecked Sendable {
    static let defaultContainerID = "iCloud.com.dantopspin.moneyapp"
    static let zoneName = "PersonalLedger"
    static let maxBatchSize = 200

    private let containerID: String

    init(containerID: String = CloudKitPersonalSyncTransport.defaultContainerID) {
        self.containerID = containerID
    }

    private var container: CKContainer {
        CKContainer(identifier: containerID)
    }

    private var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
    }

    func accountIdentifier() async throws -> String {
        do {
            let status = try await container.accountStatus()
            guard status == .available else { throw PersonalSyncError.iCloudUnavailable }
            let recordID = try await container.userRecordID()
            return recordID.recordName
        } catch let error as PersonalSyncError {
            throw error
        } catch let error as CKError {
            throw mapCKError(error)
        } catch {
            throw PersonalSyncError.cloudError(error.localizedDescription)
        }
    }

    func ensureZone() async throws {
        do {
            let zone = CKRecordZone(zoneID: zoneID)
            _ = try await container.privateCloudDatabase.modifyRecordZones(saving: [zone], deleting: [])
        } catch let error as CKError {
            throw mapCKError(error)
        } catch {
            throw PersonalSyncError.cloudError(error.localizedDescription)
        }
    }

    func fetchChanges(since token: Data?) async throws -> PersonalSyncDelta {
        let serverToken = token.flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        return try await fetchZoneChanges(token: serverToken, retriedAfterReset: false)
    }

    private func fetchZoneChanges(token: CKServerChangeToken?, retriedAfterReset: Bool) async throws -> PersonalSyncDelta {
        var delta = PersonalSyncDelta(isFullFetch: token == nil)
        var currentToken = token
        var moreComing = true

        while moreComing {
            do {
                let result = try await container.privateCloudDatabase.recordZoneChanges(
                    inZoneWith: zoneID,
                    since: currentToken
                )
                for (_, modification) in result.modificationResultsByID {
                    let mod = try modification.get()
                    guard let decoded = decode(mod.record) else { throw PersonalSyncError.corruptedRemoteData }
                    delta.upserts.append(decoded)
                }
                for deletion in result.deletions {
                    delta.deletions.append(deletion.recordID.recordName)
                }
                currentToken = result.changeToken
                moreComing = result.moreComing
            } catch let error as CKError where error.code == .changeTokenExpired && !retriedAfterReset {
                return try await fetchZoneChanges(token: nil, retriedAfterReset: true)
            } catch let error as CKError where error.code == .zoneNotFound {
                // A disappeared zone is not evidence of individual deletions.
                // Pause instead of returning an invented empty remote ledger.
                throw PersonalSyncError.cloudError(String(localized: "The iCloud ledger zone is unavailable."))
            } catch let error as CKError {
                throw mapCKError(error)
            } catch {
                throw PersonalSyncError.cloudError(error.localizedDescription)
            }
        }

        if let currentToken {
            delta.nextToken = try? NSKeyedArchiver.archivedData(withRootObject: currentToken, requiringSecureCoding: true)
        }
        return delta
    }

    func push(upserts: [PersonalSyncRecord], deletions: [String]) async throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        let ckRecords = upserts.map(encode)
        let ckDeleteIDs = deletions.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }

        var saveIndex = 0
        var deleteIndex = 0
        while saveIndex < ckRecords.count || deleteIndex < ckDeleteIDs.count {
            let saveEnd = min(saveIndex + Self.maxBatchSize, ckRecords.count)
            let remaining = Self.maxBatchSize - (saveEnd - saveIndex)
            let deleteEnd = min(deleteIndex + remaining, ckDeleteIDs.count)

            let batchSave = Array(ckRecords[saveIndex..<saveEnd])
            let batchDelete = Array(ckDeleteIDs[deleteIndex..<deleteEnd])
            saveIndex = saveEnd
            deleteIndex = deleteEnd

            do {
                let result = try await container.privateCloudDatabase.modifyRecords(
                    saving: batchSave,
                    deleting: batchDelete,
                    savePolicy: .changedKeys
                )
                for (_, saved) in result.saveResults {
                    _ = try saved.get()
                }
                for (_, deleted) in result.deleteResults {
                    do {
                        _ = try deleted.get()
                    } catch let err as CKError where err.code == .unknownItem {
                        continue // Already deleted on server — idempotent.
                    }
                }
            } catch let error as CKError {
                throw mapCKError(error)
            } catch {
                throw PersonalSyncError.cloudError(error.localizedDescription)
            }
        }
    }

    func deleteZone() async throws {
        do {
            _ = try await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: [zoneID])
        } catch let error as CKError where error.code == .zoneNotFound {
            return
        } catch let error as CKError {
            throw mapCKError(error)
        } catch {
            throw PersonalSyncError.cloudError(error.localizedDescription)
        }
    }

    private func encode(_ record: PersonalSyncRecord) -> CKRecord {
        let ck = CKRecord(recordType: record.kind.rawValue, recordID: CKRecord.ID(recordName: record.key, zoneID: zoneID))
        ck["payload"] = record.payload as CKRecordValue
        ck["updatedAt"] = record.updatedAt as CKRecordValue
        ck["schemaVersion"] = record.schemaVersion as CKRecordValue
        if let attachmentData = record.attachmentData {
            let tempURL = FileManager.default.temporaryDirectory.appending(path: "ck-attach-\(UUID().uuidString).dat")
            if (try? attachmentData.write(to: tempURL, options: .atomic)) != nil {
                ck["attachment"] = CKAsset(fileURL: tempURL)
            }
        }
        return ck
    }

    private func decode(_ ck: CKRecord) -> PersonalSyncRecord? {
        guard let kind = PersonalSyncRecord.Kind(rawValue: ck.recordType),
              let payload = ck["payload"] as? Data,
              let updatedAt = ck["updatedAt"] as? Date else { return nil }
        guard let schemaVersion = ck["schemaVersion"] as? Int else { return nil }
        var attachmentData: Data?
        if let asset = ck["attachment"] as? CKAsset, let url = asset.fileURL {
            attachmentData = try? Data(contentsOf: url)
        }
        return PersonalSyncRecord(
            key: ck.recordID.recordName,
            kind: kind,
            payload: payload,
            updatedAt: updatedAt,
            schemaVersion: schemaVersion,
            attachmentData: attachmentData
        )
    }

    private func mapCKError(_ error: CKError) -> PersonalSyncError {
        switch error.code {
        case .notAuthenticated, .permissionFailure, .badContainer, .missingEntitlement:
            return .iCloudUnavailable
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited:
            return .offline
        default:
            return .cloudError(error.localizedDescription)
        }
    }
}
