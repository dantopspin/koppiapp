@preconcurrency import CloudKit
import Foundation

struct FamilyCloudSessionTransportHooks: Sendable {
    let containerID: String
    let accountStatus: @Sendable () async throws -> CKAccountStatus
    let userRecordName: @Sendable () async throws -> String
    let sharedRecordZones: @Sendable () async throws -> [CKRecordZone]
    let privateRecordZones: @Sendable () async throws -> [CKRecordZone]
    let authorizeShare: @Sendable (FamilyZoneBinding) async throws -> FamilyCloudSession.Access
    let readZone: @Sendable (FamilyZoneBinding, Bool) async throws -> FamilyServerSnapshot

    init(
        containerID: String = "iCloud.com.dantopspin.moneyapp.test",
        accountStatus: @escaping @Sendable () async throws -> CKAccountStatus = { .available },
        userRecordName: @escaping @Sendable () async throws -> String,
        sharedRecordZones: @escaping @Sendable () async throws -> [CKRecordZone] = { [] },
        privateRecordZones: @escaping @Sendable () async throws -> [CKRecordZone] = { [] },
        authorizeShare: @escaping @Sendable (FamilyZoneBinding) async throws -> FamilyCloudSession.Access = { _ in throw FamilyCloudTransportError.accessDenied },
        readZone: @escaping @Sendable (FamilyZoneBinding, Bool) async throws -> FamilyServerSnapshot = { _, _ in throw FamilyCloudTransportError.incompleteRemote }
    ) {
        self.containerID = containerID
        self.accountStatus = accountStatus
        self.userRecordName = userRecordName
        self.sharedRecordZones = sharedRecordZones
        self.privateRecordZones = privateRecordZones
        self.authorizeShare = authorizeShare
        self.readZone = readZone
    }
}

/// Opt-in development session. There is no production caller. A single
/// session per account serializes manual operations across private and shared
/// databases. No cached data is returned before live CKShare verification.
/// Commerce capability is injected independently of CloudKit membership.
actor FamilyCloudSession {
    enum Access: Equatable, Sendable {
        case owner, editor, viewer
        var canWrite: Bool { self != .viewer }
    }

    struct View: Sendable {
        let ledger: FamilyLedgerStorage.Opened
        let access: Access
        let commerceAllowsWrite: Bool
        enum WriteRestriction: Equatable, Sendable { case permission, conflict, capacity }
        let writeRestriction: WriteRestriction?
        var canWrite: Bool { writeRestriction == nil }
    }

    private struct Registration {
        let binding: FamilyZoneBinding
        let storage: FamilyLedgerStorage
    }

    /// A live capability supplied by the single app PurchaseManager.
    /// Defaults to denied in an unconfigured test/development session.
    private let familyPermission: @Sendable () async -> Bool
    private let container: CKContainer?
    private let hooks: FamilyCloudSessionTransportHooks?
    private let accountID: String
    private let root: URL
    private let privateEngine: any FamilyCloudEngineTransport
    private let sharedEngine: any FamilyCloudEngineTransport
    private var registrations: [UUID: Registration] = [:]
    private var leases: [UUID: FamilyOfflineAccessLease] = [:]
    private var networkUnavailable = false
    private var busy = false
    private var systemSharing = SystemSharingGate()
    private var closed = false

    static func connect(container: CKContainer, root: URL = FamilySpaceScope.defaultRoot,
                        familyPermission: @escaping @Sendable () async -> Bool = { false }) async throws -> FamilyCloudSession {
        // Cold start can temporarily return couldNotDetermine. Never
        // provision or open caches until identity is actually verified.
        var status = try await container.accountStatus()
        for delay in [2, 4, 10] where status == .couldNotDetermine {
            try await Task.sleep(for: .seconds(delay))
            status = try await container.accountStatus()
        }
        if status == .couldNotDetermine || status == .temporarilyUnavailable {
            throw FamilyCloudTransportError.accountUnavailable
        }
        guard status == .available, let containerID = container.containerIdentifier else {
            throw FamilyCloudTransportError.accessDenied
        }
        let id = try await container.userRecordID().recordName
        let scope = try FamilySpaceScope(spaceID: UUID(), accountIdentifier: id)
        let ownerState = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding,
            containerID: containerID, database: .ownerPrivate, root: root)
        let participantState = try FamilyCloudEngineStateStore(accountBinding: scope.storageBinding,
            containerID: containerID, database: .participantShared, root: root)
        return FamilyCloudSession(container: container, accountID: id, root: root, familyPermission: familyPermission,
            privateEngine: FamilyCloudDatabaseEngine(database: container.privateCloudDatabase, stateStore: ownerState, accountID: id),
            sharedEngine: FamilyCloudDatabaseEngine(database: container.sharedCloudDatabase, stateStore: participantState, accountID: id))
    }

    private init(container: CKContainer, accountID: String, root: URL,
                 familyPermission: @escaping @Sendable () async -> Bool,
                 privateEngine: FamilyCloudDatabaseEngine, sharedEngine: FamilyCloudDatabaseEngine) {
        self.familyPermission = familyPermission
        self.container = container
        self.hooks = nil
        self.accountID = accountID
        self.root = root
        self.privateEngine = privateEngine
        self.sharedEngine = sharedEngine
    }

    init(accountID: String, root: URL,
         familyPermission: @escaping @Sendable () async -> Bool = { false },
         privateEngine: any FamilyCloudEngineTransport,
         sharedEngine: any FamilyCloudEngineTransport,
         hooks: FamilyCloudSessionTransportHooks) {
        self.familyPermission = familyPermission
        self.container = nil
        self.hooks = hooks
        self.accountID = accountID
        self.root = root
        self.privateEngine = privateEngine
        self.sharedEngine = sharedEngine
    }

    private var resolvedContainerID: String? {
        hooks?.containerID ?? container?.containerIdentifier
    }

    private func requireContainer() throws -> CKContainer {
        guard let container else { throw FamilyCloudTransportError.closed }
        return container
    }

    private func readRemoteZone(binding: FamilyZoneBinding, allowDeletedShare: Bool = false) async throws -> FamilyServerSnapshot {
        if let hooks {
            return try await hooks.readZone(binding, allowDeletedShare)
        }
        return try await FamilyCloudZoneReader.read(database: try database(for: binding), binding: binding,
                                                    allowDeletedShare: allowDeletedShare)
    }

    /// Open an existing initialized ledger. No auto-creation on read errors.
    func openAuthorized(binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            try requireReadyOwner(binding)
            let access = try await authorize(binding)
            if let existing = registrations[binding.spaceID] {
                guard existing.binding == binding else { throw FamilyCloudTransportError.accessDenied }
                return try await makeView(ledger: try await existing.storage.currentView(), access: access)
            }
            let storage = try makeStorage(binding)
            let ledger = try await storage.openExisting()
            guard ledger.checkpoint?.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            let verified = try await authorize(binding)
            registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
            return try await makeView(ledger: ledger, access: verified)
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
            return try await joinAuthorized(binding)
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
            try requireReadyOwner(binding)
            let registration = try registered(binding)
            let access = try await authorize(binding)
            guard access.canWrite else { throw FamilyCloudTransportError.accessDenied }
            try await requireFamilyPermission()
            let ledger = try await registration.storage.commit(snapshot, expecting: revision)
            let verified = try await authorize(binding)
            return try await makeView(ledger: ledger, access: verified)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Explicit reviewed conflict repair. The UI must show the authorized
    /// ledger's conflict evidence and obtain deliberate choices; it must not
    /// call this as a retry or automatic merge. Fetch again before deciding,
    /// and never publish from an obsolete review. This persists local intent
    /// only; the regular guarded transport performs any subsequent send.
    func resolveConflict(binding: FamilyZoneBinding, expecting revision: FamilyLedgerStorage.Revision,
                         reviewedHead: UUID, choices: [FamilyRecordKey: FamilyResolutionChoice]) async throws -> View {
        try begin()
        defer { busy = false }
        do {
            try requireReadyOwner(binding)
            let entry = try registered(binding)
            let initial = try await entry.storage.currentView()
            guard initial.revision == revision, initial.checkpoint?.blocked != nil,
                  initial.checkpoint?.server.ledgerHead == reviewedHead else {
                throw FamilySyncQueueError.staleReview
            }
            guard (try await authorize(binding)).canWrite else { throw FamilyCloudTransportError.accessDenied }
            try await requireFamilyPermission()
            let remote = try await readRemoteZone(binding: binding)
            let access = try await authorize(binding)
            guard access.canWrite else { throw FamilyCloudTransportError.accessDenied }
            try await requireFamilyPermission()
            let resolved = try await entry.storage.resolveReview(expecting: revision, remote: remote,
                reviewedHead: reviewedHead, choices: choices)
            let verified = try await authorize(binding)
            return try await makeView(ledger: resolved, access: verified)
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
            try requireReadyOwner(binding)
            return try await syncRegistered(binding: binding)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Requires the session's operation lease (busy).
    private func syncRegistered(binding: FamilyZoneBinding) async throws -> View {
        let registration = try registered(binding)
        _ = try await authorize(binding)
        let remote = try await readRemoteZone(binding: binding)
        let access = try await authorize(binding)
        let initial = try await registration.storage.currentView()
        let ledger: FamilyLedgerStorage.Opened
        if let interrupted = initial.checkpoint?.inFlight {
            ledger = try await registration.storage.recoverUpload(attemptID: interrupted.id, remote: remote)
        } else {
            ledger = try await registration.storage.acceptRemote(remote)
        }
        guard access.canWrite, ledger.checkpoint?.blocked == nil, await familyPermission(), !closed else {
            return try await makeView(ledger: ledger, access: access)
        }
        do { try ledger.checkpoint?.checkUploadCapacity() }
        catch {
            // New remote state (e.g. a larger plan) can raise the request
            // size. Keep the valid ledger readable and mark capacity rather
            // than spinning a retry or dropping already durable intent.
            return try await makeView(ledger: ledger, access: access)
        }
        guard let prepared = try await registration.storage.prepareUpload(expecting: ledger.revision) else {
            return try await makeView(ledger: ledger, access: access)
        }
        let sendAccess = try await authorize(binding)
        guard sendAccess.canWrite else { throw FamilyCloudTransportError.accessDenied }
        try await requireFamilyPermission()
        let engine = engine(for: binding)
        let saved = try await engine.send(prepared.attempt, zoneID: FamilyCloudZoneReader.zoneID(for: binding))
        let verified = try await authorize(binding)
        let committed = try await registration.storage.acknowledgeUpload(attemptID: prepared.attempt.id, saved: saved)
        do {
            try await engine.persistAfterFinancialCommit()
        } catch FamilyCloudTransportError.closed {
            throw FamilyCloudTransportError.closed
        } catch {
            // Auxiliary CKSyncEngine cursor persistence is recoverable on the next session;
            // do not fail an already-committed financial acknowledgement.
        }
        return try await makeView(ledger: committed, access: verified)
    }

    func close() async {
        closed = true
        systemSharing.invalidate()
        let all = Array(registrations.values)
        registrations.removeAll()
        leases.removeAll()
        for entry in all { await entry.storage.close() }
        await privateEngine.close()
        await sharedEngine.close()
    }

    private func requireFamilyPermission() async throws {
        guard await familyPermission(), !closed else { throw FamilyPurchaseAccessError.subscriptionRequired }
    }

    private func makeView(ledger: FamilyLedgerStorage.Opened, access: Access) async throws -> View {
        let permitted: Bool
        if access.canWrite { permitted = await familyPermission() } else { permitted = false }
        guard !closed else { throw FamilyCloudTransportError.closed }
        let restriction: View.WriteRestriction?
        if !access.canWrite || !permitted {
            restriction = .permission
        } else if let checkpoint = ledger.checkpoint {
            if checkpoint.blocked != nil { restriction = .conflict }
            else {
                do { try checkpoint.checkUploadCapacity(); restriction = nil }
                catch { restriction = .capacity }
            }
        } else { restriction = .permission }
        return View(ledger: ledger, access: access, commerceAllowsWrite: permitted, writeRestriction: restriction)
    }

    private func begin() throws {
        guard !closed else { throw FamilyCloudTransportError.closed }
        guard !busy, !systemSharing.isReserved else { throw FamilyCloudTransportError.busy }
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

    private func database(for binding: FamilyZoneBinding) throws -> CKDatabase {
        let container = try requireContainer()
        return binding.database == .ownerPrivate ? container.privateCloudDatabase : container.sharedCloudDatabase
    }

    private func engine(for binding: FamilyZoneBinding) -> any FamilyCloudEngineTransport {
        binding.database == .ownerPrivate ? privateEngine : sharedEngine
    }

    private func assertAccount() async throws {
        try Task.checkCancellation()
        guard !closed, !(await privateEngine.isInvalidated()), !(await sharedEngine.isInvalidated()) else {
            await close()
            throw FamilyCloudTransportError.closed
        }
        let status: CKAccountStatus
        let currentRecordName: String
        if let hooks {
            status = try await hooks.accountStatus()
            if status == .couldNotDetermine || status == .temporarilyUnavailable {
                throw FamilyCloudTransportError.accountUnavailable
            }
            guard status == .available else {
                await close()
                throw FamilyCloudTransportError.accessDenied
            }
            currentRecordName = try await hooks.userRecordName()
        } else {
            let container = try requireContainer()
            status = try await container.accountStatus()
            if status == .couldNotDetermine || status == .temporarilyUnavailable {
                throw FamilyCloudTransportError.accountUnavailable
            }
            guard status == .available else {
                await close()
                throw FamilyCloudTransportError.accessDenied
            }
            currentRecordName = try await container.userRecordID().recordName
        }
        guard currentRecordName == accountID, !closed else {
            await close()
            throw FamilyCloudTransportError.accessDenied
        }
    }

    private func authorize(_ binding: FamilyZoneBinding, allowQuarantinedLeave: Bool = false) async throws -> Access {
        try await assertAccount()
        try binding.validate(spaceID: binding.spaceID)
        if binding.database == .ownerPrivate {
            guard binding.ownerRecordName == accountID else { throw FamilyCloudTransportError.accessDenied }
        } else {
            guard binding.ownerRecordName != accountID, binding.ownerRecordName != CKCurrentUserDefaultName else {
                throw FamilyCloudTransportError.accessDenied
            }
        }
        if binding.database == .participantShared, !allowQuarantinedLeave,
           try quarantine(for: binding).isQuarantined(binding) {
            throw FamilyCloudTransportError.membershipRevoked
        }
        if let hooks {
            do {
                let access = try await hooks.authorizeShare(binding)
                try await assertAccount()
                rememberLease(access, binding: binding)
                return access
            } catch FamilyCloudTransportError.membershipRevoked where binding.database == .participantShared {
                try await assertAccount()
                leases.removeValue(forKey: binding.spaceID)
                try await quarantineMembership(binding)
                throw FamilyCloudTransportError.membershipRevoked
            }
        }
        let zone = FamilyCloudZoneReader.zoneID(for: binding)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
        let record: CKRecord
        do {
            record = try await database(for: binding).record(for: shareID)
        } catch let error as CKError where binding.database == .participantShared &&
            [.unknownItem, .zoneNotFound, .userDeletedZone, .permissionFailure].contains(error.code) {
            try await assertAccount()
            try await quarantineMembership(binding)
            throw FamilyCloudTransportError.membershipRevoked
        }
        try await assertAccount()
        guard let share = record as? CKShare, share.recordID == shareID,
              share.publicPermission == .none, let member = share.currentUserParticipant,
              member.acceptanceStatus == .accepted,
              member.userIdentity.userRecordID?.recordName == accountID else {
            // A fetched share without verified membership is denied, not
            // interpreted as a network failure or permission to reuse a lease.
            leases.removeValue(forKey: binding.spaceID)
            if binding.database == .participantShared,
               let share = record as? CKShare,
               share.currentUserParticipant == nil || share.currentUserParticipant?.acceptanceStatus == .removed {
                try await quarantineMembership(binding)
                throw FamilyCloudTransportError.membershipRevoked
            }
            throw FamilyCloudTransportError.accessDenied
        }
        // A private-zone binding uses the actual owner identity locally but
        // CKCurrentUserDefaultName in its CKRecordZone.ID.
        if binding.database == .ownerPrivate {
            guard member.role == .owner, member.permission == .readWrite else {
                throw FamilyCloudTransportError.accessDenied
            }
            rememberLease(.owner, binding: binding)
            return .owner
        }
        guard member.role == .privateUser,
              share.owner.userIdentity.userRecordID?.recordName == binding.ownerRecordName else {
            throw FamilyCloudTransportError.accessDenied
        }
        switch member.permission {
        case .readWrite:
            rememberLease(.editor, binding: binding)
            return .editor
        case .readOnly:
            rememberLease(.viewer, binding: binding)
            return .viewer
        default: throw FamilyCloudTransportError.accessDenied
        }
    }

    private func reactToAccessFailure(_ error: Error, binding: FamilyZoneBinding) async {
        // Fail closed on authorization uncertainty. Never erase financial
        // data automatically. The future UI must clear any displayed View.
        let accessError: Bool
        if let transport = error as? FamilyCloudTransportError {
            switch transport {
            case .accessDenied, .closed, .membershipRevoked: accessError = true
            case .cloudFailure(let code, _):
                let accessCodes: [CKError.Code] = [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone, .unknownItem]
                accessError = accessCodes.contains { $0.rawValue == code }
            default: accessError = false
            }
        } else if let cloud = error as? CKError {
            accessError = [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone, .unknownItem].contains(cloud.code)
        } else { accessError = false }
        if accessError { await unregister(binding) }
    }
}


// MARK: - Owner provisioning, private invitation and membership lifecycle

extension FamilyCloudSession {
    /// The caller explicitly creates an EMPTY Family space. No Personal
    /// snapshot, balance, payment or account is implicitly transferred.
    func createOwner(currencyCode: String, now: Date, calendar: Calendar) async throws -> View {
        try begin()
        defer { busy = false }
        try await assertAccount()
        try await requireFamilyPermission()
        // Discover private zones before allowing creation. An existing
        // active zone, or an unfinished local creation, must be restored.
        let found = try await discoverOwned()
        let intents = try provisioningStore(spaceID: UUID()).list()
        guard !found.contains(where: { space in space.shared || !intents.contains(where: { intent in
            intent.spaceID == space.binding.spaceID && intent.phase == .stopped
        }) }), !intents.contains(where: { $0.phase != .stopped }) else {
            throw FamilyShareLifecycleError.existingSpace
        }
        let id = UUID()
        let journal = try provisioningStore(spaceID: id)
        let intent = try journal.create(currencyCode: currencyCode, now: now, calendar: calendar)
        return try await finishOwner(intent: intent, journal: journal)
    }

    /// Shows recoverable creation and stop-sharing intents after an app crash.
    /// No mutation or implicit retry on launch.
    func ownerProvisioningIntents() async throws -> [FamilyOwnerProvisioning] {
        try begin()
        defer { busy = false }
        try await assertAccount()
        let intents = try provisioningStore(spaceID: UUID()).list()
        try await assertAccount()
        return intents
    }

    /// Resume the same UUID and exact original input, never provision another
    /// zone on an ambiguous response. A finished or stopped intent is not a
    /// request to create a new CKShare.
    func resumeOwner(spaceID: UUID) async throws -> View {
        try begin()
        defer { busy = false }
        try await assertAccount()
        let journal = try provisioningStore(spaceID: spaceID)
        guard let intent = try journal.load() else { throw FamilyShareLifecycleError.invalidProvisioning }
        return try await finishOwner(intent: intent, journal: journal)
    }

    private func requireReadyOwner(_ binding: FamilyZoneBinding) throws {
        if binding.database == .ownerPrivate {
            guard try provisioningStore(spaceID: binding.spaceID).load()?.phase == .ready else {
                throw FamilyShareLifecycleError.notReady
            }
        }
    }

    private func provisioningStore(spaceID: UUID) throws -> FamilyOwnerProvisioningStore {
        guard let containerID = resolvedContainerID else { throw FamilyCloudTransportError.accessDenied }
        return FamilyOwnerProvisioningStore(scope: try FamilySpaceScope(spaceID: spaceID, accountIdentifier: accountID),
                                            containerID: containerID, root: root)
    }

    private func finishOwner(intent: FamilyOwnerProvisioning, journal: FamilyOwnerProvisioningStore) async throws -> View {
        let binding = FamilyZoneBinding(spaceID: intent.spaceID, database: .ownerPrivate, ownerRecordName: accountID)
        do {
            guard intent.phase == .preparing || intent.phase == .ready else {
                throw FamilyShareLifecycleError.stopped
            }
            if intent.phase == .preparing { try await requireFamilyPermission() }
            let storage: FamilyLedgerStorage
            let opened: FamilyLedgerStorage.Opened
            if let entry = registrations[binding.spaceID] {
                guard entry.binding == binding else { throw FamilyCloudTransportError.accessDenied }
                storage = entry.storage
                opened = try await storage.currentView()
            } else {
                storage = try makeStorage(binding)
                do { opened = try await storage.openExisting() }
                catch FamilyLedgerStorage.StorageError.notFound where intent.phase == .preparing {
                    opened = try await storage.createEmpty(currencyCode: intent.currencyCode, now: intent.createdAt,
                                                           calendar: intent.calendar)
                }
            }
            if intent.phase == .ready {
                guard opened.checkpoint?.binding == binding else { throw FamilyShareLifecycleError.invalidProvisioning }
                let access = try await authorize(binding)
                registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
                return try await makeView(ledger: opened, access: access)
            }

            if opened.checkpoint == nil {
                // Provision only with an unfinished intent and a fresh local
                // ledger. Never resurrect a stopped/previously seeded share.
                try await ensureEmptyOwnerZoneAndShare(binding)
                let empty = try await readRemoteZone(binding: binding)
                _ = try await authorize(binding)
                _ = try await storage.startOwnerSync(emptyServer: empty, expecting: opened.revision)
            } else {
                guard opened.checkpoint?.binding == binding else { throw FamilyShareLifecycleError.invalidProvisioning }
            }

            // The initial invitation is not available while the seed is
            // pending. A crash after the seed upload uses frozen-attempt recovery.
            _ = try await authorize(binding)
            registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
            _ = try await syncRegistered(binding: binding)
            let verifiedRemote = try await readRemoteZone(binding: binding)
            let access = try await authorize(binding)
            let committed = try await storage.currentView()
            guard let checkpoint = committed.checkpoint, checkpoint.pendingCount == 0,
                  checkpoint.inFlight == nil, checkpoint.blocked == nil,
                  !verifiedRemote.records.records.isEmpty, checkpoint.desired == verifiedRemote.records else {
                throw FamilyShareLifecycleError.notReady
            }
            // Verify this is a complete valid financial snapshot, not just a
            // successful CloudKit operation or an empty share record.
            _ = try FamilyRecordCodec.snapshot(from: verifiedRemote.records)
            let refreshed = try await storage.acceptRemote(verifiedRemote)
            _ = try journal.advance(intent, to: .ready)
            return try await makeView(ledger: refreshed, access: access)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    private func ensureEmptyOwnerZoneAndShare(_ binding: FamilyZoneBinding) async throws {
        try await assertAccount()
        try await requireFamilyPermission()
        guard binding.database == .ownerPrivate, binding.ownerRecordName == accountID else {
            throw FamilyCloudTransportError.accessDenied
        }
        let database = try requireContainer().privateCloudDatabase
        let zoneID = FamilyCloudZoneReader.zoneID(for: binding)
        let zone: CKRecordZone
        do {
            zone = try await database.recordZone(for: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            try await assertAccount()
            let result = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            guard let saved = result.saveResults[zoneID] else { throw FamilyShareLifecycleError.incompleteMutation }
            zone = try saved.get()
        }
        try await assertAccount()
        guard zone.zoneID == zoneID, zone.capabilities.contains(.zoneWideSharing),
              zone.capabilities.contains(.atomic) else { throw FamilyShareLifecycleError.unsupportedZone }
        let remote = try await FamilyCloudZoneReader.read(database: database, binding: binding)
        guard remote.records.records.isEmpty else { throw FamilySyncQueueError.ownerMustStartEmpty }

        if let existing = try await optionalShare(binding) {
            // Recover a prior share creation response, without adding or
            // inviting anyone. An unexpected existing member blocks creation.
            guard existing.participants.allSatisfy({ $0.role == .owner || $0.acceptanceStatus == .removed }) else {
                throw FamilyShareLifecycleError.unexpectedShare
            }
        } else {
            try await assertAccount()
            try await requireFamilyPermission()
            let share = CKShare(recordZoneID: zoneID)
            share.publicPermission = .none
            share[CKShare.SystemFieldKey.title] = "Koppi Family" as NSString
            _ = try await saveShare(share, binding: binding)
        }
        _ = try await authorize(binding)
    }

    /// The native invite/management sheet must only use this already verified
    /// zone-wide share, never create a second share or expose a raw public URL.
    struct SystemSharingReservation: Equatable, Sendable {
        let id: UUID
        let binding: FamilyZoneBinding
    }

    /// Pure reservation identity, independently unit-testable. An old UIKit
    /// callback can never release a different controller's session fence.
    struct SystemSharingGate: Sendable {
        private(set) var active: SystemSharingReservation?
        var isReserved: Bool { active != nil }

        mutating func reserve(_ binding: FamilyZoneBinding) throws -> SystemSharingReservation {
            guard !isReserved else { throw FamilyCloudTransportError.busy }
            guard binding.database == .ownerPrivate else { throw FamilyCloudTransportError.accessDenied }
            let reservation = SystemSharingReservation(id: UUID(), binding: binding)
            active = reservation
            return reservation
        }

        func matches(_ reservation: SystemSharingReservation) -> Bool { active == reservation }

        mutating func release(_ reservation: SystemSharingReservation) {
            if matches(reservation) { active = nil }
        }

        mutating func invalidate() { active = nil }
    }

    struct SystemSharingTicket: Sendable {
        let reservation: SystemSharingReservation
        let share: CKShare
        let containerID: String
    }

    struct SystemSharingResult: Sendable {
        let binding: FamilyZoneBinding
        let archived: Bool
    }

    /// Lookup for nonmutating inspection. Native management UI MUST reserve
    /// the session with beginSystemSharing instead of presenting this directly.
    func shareForInvitation(binding: FamilyZoneBinding) async throws -> CKShare {
        try begin()
        defer { busy = false }
        return try await verifiedInvitationShare(binding: binding, requireDrained: false)
    }

    /// Apple may remove participants or delete the share within its controller.
    /// Fence this entire account's local Family mutation/sync operations while
    /// the controller is onscreen; do not open it with unresolved ledger writes.
    func beginSystemSharing(binding: FamilyZoneBinding) async throws -> SystemSharingTicket {
        try begin()
        defer { busy = false }
        let share = try await verifiedInvitationShare(binding: binding, requireDrained: true)
        guard !closed, let containerID = resolvedContainerID else { throw FamilyCloudTransportError.closed }
        let reservation = try systemSharing.reserve(binding)
        return SystemSharingTicket(reservation: reservation, share: share, containerID: containerID)
    }

    /// Reconcile actual server truth on dismissal (including cancel and
    /// failed-save). Never call stopSharing a second time in response to a
    /// native callback. The private zone survives external share deletion.
    /// A failed reconciliation releases the fence but unregisters the ledger
    /// until verified restoration. No callback is permission evidence.
    func finishSystemSharing(_ reservation: SystemSharingReservation) async throws -> SystemSharingResult {
        guard !closed else { throw FamilyCloudTransportError.closed }
        guard systemSharing.matches(reservation), !busy else { throw FamilyCloudTransportError.accessDenied }
        busy = true
        defer { busy = false; systemSharing.release(reservation) }
        let binding = reservation.binding
        do {
            try await assertAccount()
            let archive = try await optionalShare(binding) == nil
            _ = try await restoreOwnedLocked(binding: binding, archive: archive)
            guard !closed else { throw FamilyCloudTransportError.closed }
            return SystemSharingResult(binding: binding, archived: archive)
        } catch {
            await unregister(binding)
            throw error
        }
    }

    private func verifiedInvitationShare(binding: FamilyZoneBinding, requireDrained: Bool) async throws -> CKShare {
        do {
            try await requireFamilyPermission()
            let entry = try registered(binding)
            let journal = try provisioningStore(spaceID: binding.spaceID)
            guard binding.database == .ownerPrivate, try journal.load()?.phase == .ready,
                  try await authorize(binding) == .owner else { throw FamilyShareLifecycleError.notReady }
            let ledger = try await entry.storage.currentView()
            guard let checkpoint = ledger.checkpoint, checkpoint.binding == binding,
                  !checkpoint.server.records.records.isEmpty else { throw FamilyShareLifecycleError.notReady }
            if requireDrained { try requireNoPendingChanges(ledger, binding: binding) }
            guard let share = try await optionalShare(binding) else { throw FamilyShareLifecycleError.unexpectedShare }
            _ = try await authorize(binding)
            try await requireFamilyPermission()
            return share
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Inspection alone does not accept the invitation. Call only after
    /// receiving metadata from the native system callback or an explicit link.
    func inspectInvitation(_ metadata: CKShare.Metadata) async throws -> FamilyZoneBinding {
        try begin()
        defer { busy = false }
        try await assertAccount()
        return try validatedInvitation(metadata)
    }

    /// Caller must obtain explicit user confirmation before calling. The
    /// accepted share can be recovered through discovery even if the app
    /// terminates before creating its local participant cache.
    func acceptInvitation(_ metadata: CKShare.Metadata) async throws -> View {
        try begin()
        defer { busy = false }
        try await assertAccount()
        let binding = try validatedInvitation(metadata)
        try await requireFamilyPermission()
        guard try !quarantine(for: binding).isQuarantined(binding) else { throw FamilyCloudTransportError.membershipRevoked }
        do {
            if metadata.participantStatus == .pending {
                try await requireFamilyPermission()
                let result = try await requireContainer().accept([metadata])
                guard let accepted = result[metadata] else { throw FamilyShareLifecycleError.incompleteMutation }
                let share = try accepted.get()
                guard share.recordID == metadata.share.recordID else { throw FamilyShareLifecycleError.unexpectedShare }
            }
            try await assertAccount()
            return try await joinAuthorized(binding)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Recovery/discovery after a successful acceptance whose local write or
    /// response was lost. Returns authorized Koppi zones only, no balances.
    func discoverJoinedBindings() async throws -> [FamilyZoneBinding] {
        try begin()
        defer { busy = false }
        try await assertAccount()
        let zones = if let hooks {
            try await hooks.sharedRecordZones()
        } else {
            try await requireContainer().sharedCloudDatabase.allRecordZones()
        }
        var result: [FamilyZoneBinding] = []
        for zone in zones where zone.zoneID.zoneName.hasPrefix("KoppiFamily-v1-") {
            let binding = try FamilyShareMetadataPolicy.participantBinding(zoneID: zone.zoneID, currentAccount: accountID)
            if try quarantine(for: binding).isQuarantined(binding) { continue }
            do {
                _ = try await authorize(binding)
                result.append(binding)
            } catch FamilyCloudTransportError.membershipRevoked {
                await reactToAccessFailure(FamilyCloudTransportError.membershipRevoked, binding: binding)
                continue
            }
        }
        try await assertAccount()
        return result.sorted { $0.spaceID.uuidString < $1.spaceID.uuidString }
    }

    /// After a confirmed acceptance or discovery, use the authoritative remote
    /// ledger if local does not exist. Never replace corrupt or blocked caches.
    private func joinAuthorized(_ binding: FamilyZoneBinding) async throws -> View {
        guard binding.database == .participantShared else { throw FamilyCloudTransportError.accessDenied }
        _ = try await authorize(binding)
        let remote = try await readRemoteZone(binding: binding)
        _ = try FamilyRecordCodec.snapshot(from: remote.records)
        _ = try await authorize(binding)
        let storage: FamilyLedgerStorage
        let prior: FamilyLedgerStorage.Opened?
        if let existing = registrations[binding.spaceID] {
            guard existing.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            storage = existing.storage
            prior = try await storage.currentView()
        } else {
            storage = try makeStorage(binding)
            do { prior = try await storage.openExisting() }
            catch FamilyLedgerStorage.StorageError.notFound { prior = nil }
        }
        let ledger: FamilyLedgerStorage.Opened
        if let prior {
            guard prior.checkpoint?.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            if let attempt = prior.checkpoint?.inFlight {
                ledger = try await storage.recoverUpload(attemptID: attempt.id, remote: remote)
            } else {
                ledger = try await storage.acceptRemote(remote)
            }
        } else {
            ledger = try await storage.createJoined(remote: remote)
        }
        let access = try await authorize(binding)
        registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
        return try await makeView(ledger: ledger, access: access)
    }

    private func validatedInvitation(_ metadata: CKShare.Metadata) throws -> FamilyZoneBinding {
        guard let containerID = resolvedContainerID else { throw FamilyCloudTransportError.accessDenied }
        return try FamilyShareMetadataPolicy.binding(metadata: metadata, containerID: containerID, currentAccount: accountID)
    }

    /// Owner-only removal by CloudKit user record identity, never a display
    /// name. Pending invitations without an identity are managed via the native
    /// sheet. Removing or leaving never physically deletes any ledger record.
    func removeMember(binding: FamilyZoneBinding, userRecordName: String) async throws {
        try begin()
        defer { busy = false }
        do {
            try requireReadyOwner(binding)
            guard try await authorize(binding) == .owner, binding.database == .ownerPrivate,
                  let share = try await optionalShare(binding) else { throw FamilyCloudTransportError.accessDenied }
            guard userRecordName != accountID else { throw FamilyShareLifecycleError.cannotRemoveOwner }
            let matches = share.participants.filter { $0.userIdentity.userRecordID?.recordName == userRecordName }
            if matches.isEmpty { return } // Idempotent recovery of a successful removal.
            guard matches.count == 1, let participant = matches.first else { throw FamilyShareLifecycleError.participantNotFound }
            guard participant.role == .privateUser else { throw FamilyShareLifecycleError.cannotRemoveOwner }
            if participant.acceptanceStatus != .removed {
                share.removeParticipant(participant)
                _ = try await saveShare(share, binding: binding)
            }
            guard let verified = try await optionalShare(binding),
                  !verified.participants.contains(where: {
                      $0.userIdentity.userRecordID?.recordName == userRecordName && $0.acceptanceStatus != .removed
                  }) else { throw FamilyShareLifecycleError.incompleteMutation }
            _ = try await authorize(binding)
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    /// Explicit owner stop. Delete ONLY the zone-wide CKShare, never the zone
    /// or financial records. Journal the stopping state before the request so
    /// a lost response cannot recreate the share. A detached owner ledger
    /// access/export policy must be decided before activating this in UI.
    func stopSharing(binding: FamilyZoneBinding) async throws {
        try begin()
        defer { busy = false }
        try await assertAccount()
        guard binding.database == .ownerPrivate, binding.ownerRecordName == accountID else {
            throw FamilyCloudTransportError.accessDenied
        }
        let journal = try provisioningStore(spaceID: binding.spaceID)
        guard var intent = try journal.load() else { throw FamilyShareLifecycleError.invalidProvisioning }
        if intent.phase == .stopped { return }
        guard intent.phase == .ready || intent.phase == .stopping else { throw FamilyShareLifecycleError.notReady }
        let share = try await optionalShare(binding)
        if share != nil { guard try await authorize(binding) == .owner else { throw FamilyCloudTransportError.accessDenied } }
        if intent.phase == .ready {
            // Do not strand a local financial mutation behind a revoked share.
            let opened: FamilyLedgerStorage.Opened
            if let entry = registrations[binding.spaceID] {
                guard entry.binding == binding else { throw FamilyCloudTransportError.accessDenied }
                opened = try await entry.storage.currentView()
            } else {
                let storage = try makeStorage(binding)
                opened = try await storage.openExisting()
                await storage.close()
            }
            try requireNoPendingChanges(opened, binding: binding)
            intent = try journal.advance(intent, to: .stopping)
        }
        await unregister(binding)
        if let share {
            try await deleteShareOnly(share.recordID, binding: binding)
        }
        try await assertAccount()
        guard try await optionalShare(binding) == nil else { throw FamilyShareLifecycleError.incompleteMutation }
        _ = try journal.advance(intent, to: .stopped)
    }

    /// Participant leave is a delete of the share from shared DB only. CloudKit
    /// interprets this as leaving membership, not deleting the owner's records.
    /// If the result is ambiguous, keep the local cache closed and discover again.
    func leaveFamily(binding: FamilyZoneBinding) async throws {
        try begin()
        defer { busy = false }
        do {
            guard binding.database == .participantShared else { throw FamilyCloudTransportError.accessDenied }
            let alreadyQuarantined = try quarantine(for: binding).isQuarantined(binding)
            let access = try await authorize(binding, allowQuarantinedLeave: true)
            guard access != .owner else { throw FamilyCloudTransportError.accessDenied }
            if !alreadyQuarantined {
                let entry = try registered(binding)
                try requireNoPendingChanges(try await entry.storage.currentView(), binding: binding)
                try await quarantineMembership(binding)
            }
            await unregister(binding)
            let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: FamilyCloudZoneReader.zoneID(for: binding))
            try await deleteShareOnly(id, binding: binding)
            try await assertAccount()
            do {
                guard try await optionalShare(binding) == nil else { throw FamilyShareLifecycleError.incompleteMutation }
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .permissionFailure {
                // The shared-zone membership is no longer readable.
                try await assertAccount()
            }
        } catch {
            await reactToAccessFailure(error, binding: binding)
            throw error
        }
    }

    private func optionalShare(_ binding: FamilyZoneBinding) async throws -> CKShare? {
        try await assertAccount()
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: FamilyCloudZoneReader.zoneID(for: binding))
        do {
            let record = try await database(for: binding).record(for: id)
            try await assertAccount()
            guard let share = record as? CKShare, share.recordID == id, share.publicPermission == .none else {
                throw FamilyShareLifecycleError.unexpectedShare
            }
            return share
        } catch let error as CKError where error.code == .unknownItem {
            try await assertAccount()
            return nil
        }
    }

    private func saveShare(_ share: CKShare, binding: FamilyZoneBinding) async throws -> CKShare {
        try await assertAccount()
        guard binding.database == .ownerPrivate, binding.ownerRecordName == accountID,
              share.recordID == CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: FamilyCloudZoneReader.zoneID(for: binding)),
              share.publicPermission == .none else { throw FamilyShareLifecycleError.unexpectedShare }
        let result = try await database(for: binding).modifyRecords(saving: [share], deleting: [],
                                                                   savePolicy: .ifServerRecordUnchanged, atomically: true)
        guard let saved = result.saveResults[share.recordID],
              let returned = try saved.get() as? CKShare, returned.recordID == share.recordID,
              returned.publicPermission == .none else { throw FamilyShareLifecycleError.incompleteMutation }
        try await assertAccount()
        return returned
    }

    private func deleteShareOnly(_ id: CKRecord.ID, binding: FamilyZoneBinding) async throws {
        try await assertAccount()
        guard id == CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: FamilyCloudZoneReader.zoneID(for: binding))
        else { throw FamilyShareLifecycleError.unexpectedShare }
        let result = try await database(for: binding).modifyRecords(saving: [], deleting: [id], atomically: true)
        guard let deleted = result.deleteResults[id] else { throw FamilyShareLifecycleError.incompleteMutation }
        try deleted.get()
    }

    private func requireNoPendingChanges(_ opened: FamilyLedgerStorage.Opened, binding: FamilyZoneBinding) throws {
        guard let checkpoint = opened.checkpoint, checkpoint.binding == binding,
              checkpoint.pendingCount == 0, checkpoint.inFlight == nil, checkpoint.blocked == nil else {
            throw FamilyShareLifecycleError.notReady
        }
    }

    private func unregister(_ binding: FamilyZoneBinding) async {
        leases.removeValue(forKey: binding.spaceID)
        if let entry = registrations.removeValue(forKey: binding.spaceID) { await entry.storage.close() }
    }
}


// MARK: - Account-pinned offline policy and owner restoration

extension FamilyCloudSession {
    struct OwnedSpace: Sendable {
        let binding: FamilyZoneBinding
        let shared: Bool
    }

    /// Called by a connectivity monitor, not a delegate callback. Network
    /// recovery invalidates cached leases until membership is verified again.
    func noteNetworkAvailability(_ available: Bool) {
        if available && networkUnavailable { leases.removeAll() }
        networkUnavailable = !available
    }

    /// Account notification must call close(), not rebind to another account.
    /// Access within an online-verified session only; no cold-start offline
    /// authorization and no persisted access credential.
    func offlineView(binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        try requireReadyOwner(binding)
        let entry = try registered(binding)
        let access = try await offlineAccess(binding, writing: false)
        let ledger = try await entry.storage.currentView()
        _ = try await offlineAccess(binding, writing: false)
        return try await makeView(ledger: ledger, access: access)
    }

    func commitOffline(_ snapshot: MoneySnapshot, expecting revision: FamilyLedgerStorage.Revision,
                       binding: FamilyZoneBinding) async throws -> View {
        try begin()
        defer { busy = false }
        try requireReadyOwner(binding)
        let entry = try registered(binding)
        let access = try await offlineAccess(binding, writing: true)
        try await requireFamilyPermission()
        let ledger = try await entry.storage.commit(snapshot, expecting: revision)
        _ = try await offlineAccess(binding, writing: true)
        return try await makeView(ledger: ledger, access: access)
    }

    private func rememberLease(_ access: Access, binding: FamilyZoneBinding) {
        let role: FamilyOfflineAccessLease.Role
        switch access {
        case .owner: role = .owner
        case .editor: role = .editor
        case .viewer: role = .viewer
        }
        leases[binding.spaceID] = FamilyOfflineAccessLease(role: role, verifiedAt: ContinuousClock().now)
    }

    private func offlineAccess(_ binding: FamilyZoneBinding, writing: Bool) async throws -> Access {
        guard !(await privateEngine.isInvalidated()), !(await sharedEngine.isInvalidated()) else {
            await close()
            throw FamilyCloudTransportError.closed
        }
        guard !closed, let lease = leases[binding.spaceID],
              lease.permitsRead(now: ContinuousClock().now, offline: networkUnavailable),
              !writing || lease.permitsWrite(now: ContinuousClock().now, offline: networkUnavailable) else {
            throw FamilyCloudTransportError.offlineAccessDenied
        }
        if binding.database == .participantShared, try quarantine(for: binding).isQuarantined(binding) {
            throw FamilyCloudTransportError.membershipRevoked
        }
        switch lease.role {
        case .owner: return .owner
        case .editor: return .editor
        case .viewer: return .viewer
        }
    }

    private func quarantine(for binding: FamilyZoneBinding) throws -> FamilyMembershipQuarantine {
        guard let containerID = resolvedContainerID else { throw FamilyCloudTransportError.accessDenied }
        return FamilyMembershipQuarantine(scope: try FamilySpaceScope(spaceID: binding.spaceID, accountIdentifier: accountID),
                                          containerID: containerID, root: root)
    }

    private func quarantineMembership(_ binding: FamilyZoneBinding) async throws {
        await unregister(binding)
        do { try quarantine(for: binding).mark(binding) }
        catch {
            // An unwritable quarantine marker is a session safety failure.
            await close()
            throw error
        }
    }

    func discoverOwnedSpaces() async throws -> [OwnedSpace] {
        try begin()
        defer { busy = false }
        return try await discoverOwned()
    }

    private func discoverOwned() async throws -> [OwnedSpace] {
        try await assertAccount()
        let zones = if let hooks {
            try await hooks.privateRecordZones()
        } else {
            try await requireContainer().privateCloudDatabase.allRecordZones()
        }
        var found: [OwnedSpace] = []
        let prefix = "KoppiFamily-v1-"
        for zone in zones where zone.zoneID.zoneName.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(zone.zoneID.zoneName.dropFirst(prefix.count))),
                  zone.zoneID.zoneName == FamilyCloudRecordCodec.zoneName(spaceID: id),
                  zone.zoneID.ownerName == CKCurrentUserDefaultName else {
                throw FamilyShareLifecycleError.unexpectedShare
            }
            let binding = FamilyZoneBinding(spaceID: id, database: .ownerPrivate, ownerRecordName: accountID)
            let share = try await optionalShare(binding)
            if share != nil { _ = try await authorize(binding) }
            found.append(OwnedSpace(binding: binding, shared: share != nil))
        }
        try await assertAccount()
        return found.sorted { $0.binding.spaceID.uuidString < $1.binding.spaceID.uuidString }
    }

    /// Same account, existing private zone. No empty seed or upload during
    /// restoration. On an interrupted local restore, reuse the valid checkpoint.
    /// An unshared zone is available as a read-only owner archive only.
    func restoreOwned(binding: FamilyZoneBinding, archive: Bool) async throws -> View {
        try begin()
        defer { busy = false }
        return try await restoreOwnedLocked(binding: binding, archive: archive)
    }

    private func restoreOwnedLocked(binding: FamilyZoneBinding, archive: Bool) async throws -> View {
        try await assertAccount()
        guard binding.database == .ownerPrivate, binding.ownerRecordName == accountID else {
            throw FamilyCloudTransportError.accessDenied
        }
        let journal = try provisioningStore(spaceID: binding.spaceID)
        var intent = try journal.load()
        if intent?.phase == .preparing { throw FamilyShareLifecycleError.notReady }
        if archive {
            guard try await optionalShare(binding) == nil else { throw FamilyShareLifecycleError.unexpectedShare }
            let zone = try await requireContainer().privateCloudDatabase.recordZone(for: FamilyCloudZoneReader.zoneID(for: binding))
            guard zone.zoneID == FamilyCloudZoneReader.zoneID(for: binding) else { throw FamilyCloudTransportError.wrongDatabase }
        } else {
            guard intent == nil || intent?.phase == .ready else { throw FamilyShareLifecycleError.stopped }
            _ = try await authorize(binding)
        }
        let remote = try await readRemoteZone(binding: binding, allowDeletedShare: archive)
        _ = try FamilyRecordCodec.snapshot(from: remote.records)
        try await assertAccount()
        if archive {
            guard try await optionalShare(binding) == nil else { throw FamilyShareLifecycleError.unexpectedShare }
        } else { _ = try await authorize(binding) }

        let storage: FamilyLedgerStorage
        let previous: FamilyLedgerStorage.Opened?
        if let entry = registrations[binding.spaceID] {
            guard entry.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            storage = entry.storage
            previous = try await storage.currentView()
        } else {
            storage = try makeStorage(binding)
            do { previous = try await storage.openExisting() }
            catch FamilyLedgerStorage.StorageError.notFound { previous = nil }
        }
        let ledger: FamilyLedgerStorage.Opened
        if let previous {
            guard previous.checkpoint?.binding == binding else { throw FamilyCloudTransportError.accessDenied }
            if archive, let checkpoint = previous.checkpoint,
               checkpoint.pendingCount > 0 || checkpoint.inFlight != nil || checkpoint.blocked != nil {
                // Another device may have stopped sharing while this ledger
                // contained offline edits. Keep the exact local evidence
                // readable to its owner; never publish or silently discard it.
                ledger = previous
            } else if let attempt = previous.checkpoint?.inFlight {
                ledger = try await storage.recoverUpload(attemptID: attempt.id, remote: remote)
            } else {
                ledger = try await storage.acceptRemote(remote)
            }
        } else {
            ledger = try await storage.createRestoredOwner(remote: remote)
        }
        if archive {
            // Owners retain access to the ledger, but an archive has no
            // shared mutation path. Never reopen it as an active Family.
            guard try await optionalShare(binding) == nil else { throw FamilyShareLifecycleError.unexpectedShare }
            if let existing = intent, existing.phase == .ready {
                intent = try journal.advance(existing, to: .stopping)
            }
            if let existing = intent, existing.phase == .stopping {
                intent = try journal.advance(existing, to: .stopped)
            }
            if intent == nil {
                _ = try journal.adoptRestored(currencyCode: ledger.snapshot.plan.currencyCode, now: Date(), archive: true)
            }
            await unregister(binding)
            await storage.close()
            return try await makeView(ledger: ledger, access: .viewer)
        }
        let access = try await authorize(binding)
        if intent == nil {
            _ = try journal.adoptRestored(currencyCode: ledger.snapshot.plan.currencyCode, now: Date(), archive: false)
        }
        registrations[binding.spaceID] = Registration(binding: binding, storage: storage)
        return try await makeView(ledger: ledger, access: access)
    }
}


// MARK: - Automatic scheduler boundaries

extension FamilyCloudSession {
    func registeredBindings() -> [FamilyZoneBinding] {
        guard !closed, !systemSharing.isReserved else { return [] }
        return registrations.values.map(\.binding).filter { binding in
            (try? requireReadyOwner(binding)) != nil
        }.sorted { $0.spaceID.uuidString < $1.spaceID.uuidString }
    }

    func retryStore(for binding: FamilyZoneBinding) throws -> FamilySyncScheduleStore {
        guard !closed, let containerID = resolvedContainerID else { throw FamilyCloudTransportError.closed }
        return FamilySyncScheduleStore(scope: try FamilySpaceScope(spaceID: binding.spaceID, accountIdentifier: accountID),
                                       containerID: containerID, binding: binding, root: root)
    }
}
