@preconcurrency import CloudKit
import Foundation

/// Opt-in development session. There is no production caller. A single
/// session per account serializes manual operations across private and shared
/// databases. No cached data is returned before live CKShare verification.
/// StoreKit feature gating belongs above this membership boundary.
actor FamilyCloudSession {
    enum Access: Equatable, Sendable {
        case owner, editor, viewer
        var canWrite: Bool { self != .viewer }
    }

    struct View: Sendable {
        let ledger: FamilyLedgerStorage.Opened
        let access: Access
    }

    private struct Registration {
        let binding: FamilyZoneBinding
        let storage: FamilyLedgerStorage
    }

    private let container: CKContainer
    private let accountID: String
    private let root: URL
    private let privateEngine: FamilyCloudDatabaseEngine
    private let sharedEngine: FamilyCloudDatabaseEngine
    private var registrations: [UUID: Registration] = [:]
    private var busy = false
    private var closed = false

    static func connect(container: CKContainer, root: URL = FamilySpaceScope.defaultRoot) async throws -> FamilyCloudSession {
        guard try await container.accountStatus() == .available,
              let containerID = container.containerIdentifier else {
            throw FamilyCloudTransportError.accessDenied
        }
        let id = try await container.userRecordID().recordName
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: id)
        let ownerState = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding,
            containerID: containerID, database: .ownerPrivate, root: root)
        let participantState = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding,
            containerID: containerID, database: .participantShared, root: root)
        return FamilyCloudSession(container: container, accountID: id, root: root,
            privateEngine: FamilyCloudDatabaseEngine(database: container.privateCloudDatabase, stateStore: ownerState, accountID: id),
            sharedEngine: FamilyCloudDatabaseEngine(database: container.sharedCloudDatabase, stateStore: participantState, accountID: id))
    }

    private init(container: CKContainer, accountID: String, root: URL,
                 privateEngine: FamilyCloudDatabaseEngine, sharedEngine: FamilyCloudDatabaseEngine) {
        self.container = container
        self.accountID = accountID
        self.root = root
        self.privateEngine = privateEngine
        self.sharedEngine = sharedEngine
    }

    /// Open an existing initialized ledger. No auto-creation on read errors.
    func openAuthorized(binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            let access = try await authorize(binding)
            if let existing = registrations[binding.spaceID] {
                guard existing.binding == binding else { throw FamilyCloudTransportError.accessDenied }
                return View(ledger: try await existing.storage.currentView(), access: access)
            }
            let storage = try makeStorage(binding)
            let ledger = try await storage.openExisting()
            guard ledger.checkpoint?.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            let verified = try await authorize(binding)
            registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
            return View(ledger: ledger, access: verified)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Called after an invitation has already been accepted by CloudKit.
    /// The remote valid ledger is the seed, never a personal or blank plan.
    func bootstrapParticipant(binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            guard binding.database == .participantShared, registrations[binding.spaceID] == nil else {
                throw FamilyCloudTransportError.accessDenied
            }
            _ = try await authorize(binding)
            let remote = try await FamilyCloudZoneReader.read(database: database(for: binding), binding: binding)
            _ = try await authorize(binding)
            let storage = try makeStorage(binding)
            let ledger = try await storage.createJoined(remote: remote)
            let verified = try await authorize(binding)
            registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
            return View(ledger: ledger, access: verified)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Manual online editing boundary pending the offline UI/authorization
    /// policy. Revision checks stop an old screen overwriting a newer ledger.
    func commit(_ snapshot: MoneySnapshot, expecting revision: FamilyLedgerStorage.Revision,
                binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            let registration = try registered(binding)
            let access = try await authorize(binding)
            guard access.canWrite else { throw FamilyCloudTransportError.accessDenied }
            let ledger = try await registration.storage.commit(snapshot, expecting: revision)
            let verified = try await authorize(binding)
            return View(ledger: ledger, access: verified)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Explicit refresh/recovery, then at most one atomic send. All failed or
    /// interrupted sends retain their frozen attempt on disk; a later call
    /// reads authoritative remote state before preparing another attempt.
    func sync(binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            let registration = try registered(binding)
            _ = try await authorize(binding)
            let remote = try await FamilyCloudZoneReader.read(database: database(for: binding), binding: binding)
            let access = try await authorize(binding)
            let initial = try await registration.storage.currentView()
            let ledger: FamilyLedgerStorage.Opened
            if let interrupted = initial.checkpoint?.inFlight {
                ledger = try await registration.storage.recoverUpload(attemptID: interrupted.id, remote: remote)
            } else {
                ledger = try await registration.storage.acceptRemote(remote)
            }
            guard access.canWrite, ledger.checkpoint?.blocked == nil else {
                return View(ledger: ledger, access: access)
            }
            guard let prepared = try await registration.storage.prepareUpload(expecting: ledger.revision) else {
                return View(ledger: ledger, access: access)
            }
            let sendAccess = try await authorize(binding)
            guard sendAccess.canWrite else { throw FamilyCloudTransportError.accessDenied }
            let engine = engine(for: binding)
            let saved = try await engine.send(prepared.attempt, zoneID: FamilyCloudZoneReader.zoneID(for: binding))
            let verified = try await authorize(binding)
            let committed = try await registration.storage.acknowledgeUpload(attemptID: prepared.attempt.id, saved: saved)
            try await engine.persistAfterFinancialCommit()
            return View(ledger: committed, access: verified)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    func close() async {
        closed = true
        let all = Array(registrations.values)
        registrations.removeAll()
        for entry in all { await entry.storage.close() }
        await privateEngine.close()
        await sharedEngine.close()
    }

    private func begin() throws {
        guard !closed else { throw FamilyCloudTransportError.closed }
        guard !busy else { throw FamilyCloudTransportError.busy }
        busy = true
    }

    private func registered(_ binding: FamilyZoneBinding) throws -> Registration {
        guard let existing = registrations[binding.spaceID], existing.binding == binding else {
            throw FamilyCloudTransportError.accessDenied
        }
        return existing
    }

    private func makeStorage(_ binding: FamilyZoneBinding) throws -> FamilyLedgerStorage {
        FamilyLedgerStorage(scope: try FamilySpaceScope(spaceID: binding.spaceID, accountIdentifier: accountID), root: root)
    }

    private func database(for binding: FamilyZoneBinding) -> CKDatabase {
        binding.database == .ownerPrivate ? container.privateCloudDatabase : container.sharedCloudDatabase
    }

    private func engine(for binding: FamilyZoneBinding) -> FamilyCloudDatabaseEngine {
        binding.database == .ownerPrivate ? privateEngine : sharedEngine
    }

    private func assertAccount() async throws {
        try Task.checkCancellation()
        guard !closed, !(await privateEngine.isInvalidated()), !(await sharedEngine.isInvalidated()),
              try await container.accountStatus() == .available,
              try await container.userRecordID().recordName == accountID, !closed else {
            await close()
            throw FamilyCloudTransportError.accessDenied
        }
    }

    private func authorize(_ binding: FamilyZoneBinding) async throws -> Access {
        try await assertAccount()
        try binding.validate(spaceID: binding.spaceID)
        if binding.database == .ownerPrivate {
            guard binding.ownerRecordName == accountID else { throw FamilyCloudTransportError.accessDenied }
        } else {
            guard binding.ownerRecordName != accountID, binding.ownerRecordName != CKCurrentUserDefaultName else {
                throw FamilyCloudTransportError.accessDenied
            }
        }
        let zone = FamilyCloudZoneReader.zoneID(for: binding)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
        let record = try await database(for: binding).record(for: shareID)
        try await assertAccount()
        guard let share = record as? CKShare, share.recordID == shareID,
              share.publicPermission == .none, let member = share.currentUserParticipant,
              member.acceptanceStatus == .accepted,
              member.userIdentity.userRecordID?.recordName == accountID else {
            throw FamilyCloudTransportError.accessDenied
        }
        // A private-zone binding uses the actual owner identity locally but
        // CKCurrentUserDefaultName in its CKRecordZone.ID.
        if binding.database == .ownerPrivate {
            guard member.role == .owner, member.permission == .readWrite else {
                throw FamilyCloudTransportError.accessDenied
            }
            return .owner
        }
        guard member.role == .privateUser,
              share.owner.userIdentity.userRecordID?.recordName == binding.ownerRecordName else {
            throw FamilyCloudTransportError.accessDenied
        }
        switch member.permission {
        case .readWrite: return .editor
        case .readOnly: return .viewer
        default: throw FamilyCloudTransportError.accessDenied
        }
    }

    private func reactToAccessFailure(_ error: Error, binding: FamilyZoneBinding) async {
        // Fail closed on authorization uncertainty. Never erase financial
        // data automatically. The future UI must clear any displayed View.
        let accessError: Bool
        if let transport = error as? FamilyCloudTransportError {
            switch transport {
            case .accessDenied, .closed: accessError = true
            case .cloudFailure(let code, _):
                let accessCodes: [CKError.Code] = [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone, .unknownItem]
                accessError = accessCodes.contains { $0.rawValue == code }
            default: accessError = false
            }
        } else if let cloud = error as? CKError {
            accessError = [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone, .unknownItem].contains(cloud.code)
        } else { accessError = false }
        if accessError, let entry = registrations.removeValue(forKey: binding.spaceID) {
            await entry.storage.close()
        }
    }
}
