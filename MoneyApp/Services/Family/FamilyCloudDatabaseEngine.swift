@preconcurrency import CloudKit
import Foundation

enum FamilyCloudTransportError: Error, Equatable, Sendable {
    case busy
    case closed
    case accessDenied
    case accountUnavailable
    case membershipRevoked
    case offlineAccessDenied
    case incompleteRemote
    case incompleteSend
    case wrongDatabase
    case unexpectedRecord
    case cloudFailure(code: Int, retryAfter: TimeInterval?)
}

protocol FamilyCloudEngineTransport: Sendable {
    func isInvalidated() async -> Bool
    func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord]
    func persistAfterFinancialCommit() async throws
    func close() async
}

/// Manual-send adapter for exactly one CKDatabase. No background scheduling,
/// no delegate initiated network calls, no physical deletes. A new batch is
/// offered once only; every failure returns control to durable recovery.
actor FamilyCloudDatabaseEngine: CKSyncEngineDelegate, FamilyCloudEngineTransport {
    private struct Active {
        let zoneID: CKRecordZone.ID
        let spaceID: UUID
        let attemptID: UUID
        let records: [CKRecord]
        let expected: [FamilyRecordKey: FamilyRecord]
        var offered = false
        var saved: [FamilyRecordKey: FamilyServerRecord] = [:]
        var failure: FamilyCloudTransportError?
    }

    private let database: CKDatabase
    private let stateStore: FamilyCloudEngineStateStore
    private let accountID: String
    private var engine: CKSyncEngine?
    private var latestState: CKSyncEngine.State.Serialization?
    private var active: Active?
    private var invalidated = false

    init(database: CKDatabase, stateStore: FamilyCloudEngineStateStore, accountID: String) {
        self.database = database
        self.stateStore = stateStore
        self.accountID = accountID
    }

    func isInvalidated() -> Bool { invalidated }

    private func install() -> CKSyncEngine {
        if let engine { return engine }
        var configuration = CKSyncEngine.Configuration(database: database,
            stateSerialization: stateStore.loadRecoveringCorruption(), delegate: self)
        configuration.automaticallySync = false
        configuration.subscriptionID = "KoppiFamily-v1-" + stateStore.database.rawValue
        let created = CKSyncEngine(configuration)
        engine = created
        return created
    }

    /// Caller must have durably prepared this exact attempt and verified
    /// current authorization. CKSyncEngine's pending list is only a mirror.
    func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord] {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        guard active == nil else { throw FamilyCloudTransportError.busy }
        guard attempt.binding.database == stateStore.database,
              zoneID.zoneName == FamilyCloudRecordCodec.zoneName(spaceID: attempt.binding.spaceID),
              (stateStore.database == .ownerPrivate && database.databaseScope == .private && zoneID.ownerName == CKCurrentUserDefaultName) ||
              (stateStore.database == .participantShared && database.databaseScope == .shared && zoneID.ownerName == attempt.binding.ownerRecordName)
        else { throw FamilyCloudTransportError.wrongDatabase }
        try attempt.validateGuard(maxRecords: FamilyBatchBudget.maxResolutionAtomicRecords)
        let records = try attempt.items.map {
            try FamilyCloudRecordCodec.encode($0.value, zoneID: zoneID, systemFields: $0.previousSystemFields,
                                             ledgerHead: $0.value.key == .plan ? attempt.id : nil)
        }
        // An existing plan without its actual server tag cannot guard a
        // concurrent batch. Never reconstruct it as a new record.
        guard let plan = records.first(where: { $0.recordID.recordName == FamilyRecordKey.plan.recordName }),
              (plan.recordChangeTag != nil) == (attempt.previousLedgerHead != nil) else {
            throw FamilyCloudTransportError.incompleteSend
        }
        let syncEngine = install()
        // Restored pending engine metadata must not replay an old financial
        // attempt. Only the caller's persisted frozen attempt may upload.
        clearPending(syncEngine)
        active = Active(zoneID: zoneID, spaceID: attempt.binding.spaceID, attemptID: attempt.id, records: records,
                        expected: Dictionary(uniqueKeysWithValues: attempt.items.map { ($0.value.key, $0.value) }))
        defer {
            active = nil
            clearPending(syncEngine)
        }
        syncEngine.state.add(pendingRecordZoneChanges: records.map { .saveRecord($0.recordID) })
        try await syncEngine.sendChanges(.init(scope: .zoneIDs([zoneID])))
        guard !invalidated, !Task.isCancelled else { throw FamilyCloudTransportError.closed }
        guard let result = active else { throw FamilyCloudTransportError.incompleteSend }
        if let failure = result.failure { throw failure }
        guard result.offered, result.saved.count == result.expected.count,
              result.saved.values.allSatisfy({ result.expected[$0.value.key] == $0.value }),
              result.saved[.plan]?.ledgerHead == attempt.id else {
            throw FamilyCloudTransportError.incompleteSend
        }
        return Array(result.saved.values)
    }

    /// Only after financial acknowledgement is durable. Failure here is
    /// recoverable: the next session rebuilds pending work from the ledger.
    func persistAfterFinancialCommit() throws {
        guard !invalidated else { throw FamilyCloudTransportError.closed }
        if let latestState { try stateStore.save(latestState) }
    }

    func close() async {
        invalidated = true
        active = nil
        if let engine { await engine.cancelOperations() }
        engine = nil
        latestState = nil
    }

    private func clearPending(_ engine: CKSyncEngine) {
        engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        engine.state.remove(pendingDatabaseChanges: engine.state.pendingDatabaseChanges)
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, !invalidated, var current = active,
              !current.offered, current.failure == nil,
              current.records.allSatisfy({ context.options.scope.contains($0.recordID) }) else { return nil }
        // Scope is also limited by sendChanges above. No second batch even
        // if CloudKit retains a retryable error in its internal state.
        current.offered = true
        active = current
        return .init(recordsToSave: current.records, recordIDsToDelete: [], atomicByZone: true)
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine, !invalidated else { return }
        switch event {
        case .stateUpdate(let update):
            latestState = update.stateSerialization
        case .accountChange(let change):
            // First initialization can report sign-in for the account the
            // session has already verified. Any other transition invalidates.
            switch change.changeType {
            case .signIn(let currentUser) where currentUser.recordName == accountID:
                break
            default:
                invalidated = true
            }
        case .sentRecordZoneChanges(let sent):
            guard var current = active else { return }
            if !sent.deletedRecordIDs.isEmpty || !sent.failedRecordDeletes.isEmpty {
                current.failure = .unexpectedRecord
            }
            if let failure = Self.selectSaveFailure(from: sent.failedRecordSaves.map(\.error)) {
                current.failure = failure
            }
            for record in sent.savedRecords {
                do {
                    let decoded = try FamilyCloudRecordCodec.decode(record, spaceID: current.spaceID, zoneID: current.zoneID)
                    guard current.expected[decoded.value.key] == decoded.value,
                          decoded.ledgerHead == (decoded.value.key == .plan ? current.attemptID : nil),
                          current.saved[decoded.value.key] == nil else { throw FamilyCloudTransportError.unexpectedRecord }
                    current.saved[decoded.value.key] = FamilyServerRecord(value: decoded.value,
                        systemFields: decoded.systemFields, ledgerHead: decoded.ledgerHead)
                } catch { current.failure = .unexpectedRecord }
            }
            active = current
        default:
            // Manual reconciliation uses direct, complete zone reads. Do not
            // apply engine's partial fetch events or advance a financial base.
            break
        }
    }

    static func selectSaveFailure(from errors: [CKError]) -> FamilyCloudTransportError? {
        guard let failure = errors.first(where: { $0.code != .batchRequestFailed }) ?? errors.first else {
            return nil
        }
        return .cloudFailure(code: failure.code.rawValue, retryAfter: failure.retryAfterSeconds)
    }
}
