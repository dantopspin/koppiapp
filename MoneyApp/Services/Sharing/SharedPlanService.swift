@preconcurrency import CloudKit
import Foundation
import Observation

/// A plan shared with other people through iCloud (CloudKit zone sharing).
///
/// - The owner keeps a "SharedPlan" zone in their private database and shares
///   the whole zone. People who accept see it in their shared database.
/// - Every payment in the plan is a record that keeps who added it.
/// - The plan's limit and period live in one "plan" record; the owner's is the truth.
/// - Sync runs when the app opens, after every change, and on "Sync now".
///   No server of ours is involved: the data stays in the people's own iCloud.
@MainActor
@Observable
final class SharedPlanService {
    /// Shared plans are gated off for this release until full CloudKit share acceptance
    /// and multi-device conflict QA ship. Keeping the flag here lets tests exercise
    /// sync helpers while preventing background CloudKit sync in production.
    nonisolated static let isFeatureEnabled = false

    struct State: Codable, Equatable {
        enum Role: String, Codable {
            case owner
            case participant
        }

        var role: Role
        var zoneName: String
        var zoneOwnerName: String
        var planName: String
        /// Payments dated before this stay private to this phone.
        var joinedOn: Date
        var changeToken: Data?
        /// What this device last uploaded per payment, so only changes are sent.
        var uploaded: [UUID: String] = [:]
        var uploadedPlan: String?
    }

    struct Changes {
        var upserts: [Payment] = []
        var deletions: [UUID] = []
        var plan: SpendingPlan?
        var checkpoint: Data?
        var session: UUID?
        /// Everything in the plan rather than what changed, so what isn't here is gone.
        var isEverything = false

        var isEmpty: Bool { !isEverything && upserts.isEmpty && deletions.isEmpty && plan == nil }
    }

    enum SharingError: LocalizedError {
        case notSignedIn
        case stopped
        case incompleteSync
        case leaveBeforeDeleting

        var errorDescription: String? {
            switch self {
            case .notSignedIn: AppLanguage.localized("Sign in to iCloud in Settings to share a plan.")
            case .stopped: AppLanguage.localized("This shared plan was stopped by its owner.")
            case .incompleteSync: AppLanguage.localized("Some shared changes could not be synced. Try again.")
            case .leaveBeforeDeleting: AppLanguage.localized("Leave or stop the shared plan before deleting your data.")
            }
        }
    }

    static let containerID = "iCloud.com.dantopspin.moneyapp"
    static let zoneName = "SharedPlan"
    /// The card other people's payments are filed under (it isn't one of yours).
    nonisolated static let remoteCardID = UUID(uuidString: "5A5A5A5A-0000-4000-8000-000000000001") ?? UUID()
    static let displayNameKey = "sharedPlanDisplayName"
    private static let stateKey = "sharedPlanState"
    /// Safely below CloudKit's limit of 400 records in one request.
    nonisolated static let maxBatchSize = 200

    private var session = UUID()
    private var currentUserRecordName: String?
    private(set) var state: State?
    private(set) var share: CKShare?
    private var syncPhase = SharedSyncPhase.idle
    var isSyncing: Bool { syncPhase != .idle }
    private(set) var lastSynced: Date?
    var lastError: String?

    /// Made on first use, not at launch: creating a CKContainer without the iCloud
    /// entitlement traps, and most people never share a plan.
    var container: CKContainer {
        CKContainer(identifier: SharedPlanService.containerID)
    }

    init(state: State? = nil) {
        self.state = state ?? Self.loadState()
    }

    var isActive: Bool { state != nil }
    var isOwner: Bool { state?.role == .owner }

    /// How your payments are labelled for the others.
    var displayName: String {
        let saved = UserDefaults.standard.string(forKey: Self.displayNameKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return saved.isEmpty ? String(localized: "Me") : saved
    }

    /// Everyone in the plan except you.
    var otherParticipants: [CKShare.Participant] {
        guard let share else { return [] }
        return share.participants.filter { $0 != share.currentUserParticipant }
    }

    private var database: CKDatabase {
        state?.role == .participant ? container.sharedCloudDatabase : container.privateCloudDatabase
    }

    private var zoneID: CKRecordZone.ID? {
        state.map { CKRecordZone.ID(zoneName: $0.zoneName, ownerName: $0.zoneOwnerName) }
    }

    // MARK: Starting and stopping

    /// Owner: creates the zone, the plan record and a zone-wide share (called by the share sheet).
    func createShare(plan: SpendingPlan, planName: String) async throws -> CKShare {
        if let share { return share }
        guard try await container.accountStatus() == .available else { throw SharingError.notSignedIn }

        let zone = CKRecordZone(zoneName: Self.zoneName)
        _ = try await container.privateCloudDatabase.modifyRecordZones(saving: [zone], deleting: [])

        let newShare = CKShare(recordZoneID: zone.zoneID)
        newShare[CKShare.SystemFieldKey.title] = planName as CKRecordValue
        newShare.publicPermission = .none
        let planRecord = CloudRecords.record(for: plan, name: planName, zoneID: zone.zoneID)
        let result = try await container.privateCloudDatabase.modifyRecords(saving: [newShare, planRecord], deleting: [], savePolicy: .allKeys)
        for (_, saved) in result.saveResults { _ = try saved.get() }

        begin(State(
            role: .owner,
            zoneName: zone.zoneID.zoneName,
            zoneOwnerName: zone.zoneID.ownerName,
            planName: planName,
            joinedOn: plan.start,
            uploadedPlan: CloudRecords.signature(of: plan)
        ), share: newShare)
        return newShare
    }

    /// Participant: called when they tap the invite link.
    func accept(_ metadata: CKShare.Metadata) async throws {
        let accepted = try await container.accept(metadata)
        let zoneID = accepted.recordID.zoneID
        begin(State(
            role: .participant,
            zoneName: zoneID.zoneName,
            zoneOwnerName: zoneID.ownerName,
            planName: (accepted[CKShare.SystemFieldKey.title] as? String) ?? String(localized: "Shared plan"),
            joinedOn: .now
        ), share: accepted)
    }

    /// A new plan, started or joined: a new session, so work still running for an
    /// earlier one can tell its answer no longer applies.
    func begin(_ state: State, share: CKShare?) {
        session = UUID()
        currentUserRecordName = nil
        self.state = state
        self.share = share
        saveState()
    }

    /// Owner: deletes the zone, which ends the share for everyone.
    /// Participant: leaves; the owner's data is untouched.
    /// Returns whether this phone's plan ended: false when a newer plan began while
    /// the request was out, so the caller leaves that plan's payments alone.
    @discardableResult
    func stop() async throws -> Bool {
        try await stop { role, zoneID, shareID in
            switch role {
            case .owner:
                let result = try await self.container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: [zoneID])
                try Self.confirmDeleted(zoneID, in: result.deleteResults)
            case .participant:
                let result = try await self.container.sharedCloudDatabase.modifyRecords(saving: [], deleting: [shareID])
                try Self.confirmDeleted(shareID, in: result.deleteResults)
            }
        }
    }

    /// `stop()` with the iCloud request passed in, so tests can fail it or finish it late.
    /// This phone forgets the plan only once iCloud confirms it ended: a failed request
    /// would leave everyone else still sharing a plan this phone no longer shows.
    @discardableResult
    func stop(deletingRemotely delete: (State.Role, CKRecordZone.ID, CKRecord.ID) async throws -> Void) async throws -> Bool {
        guard let state, let zoneID else { return false }
        let session = self.session
        let shareID = share?.recordID ?? CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        try await delete(state.role, zoneID, shareID)
        // A plan joined or started while this was waiting is not the one that ended.
        guard self.session == session else { return false }
        clear()
        return true
    }

    /// A batch request succeeds as a whole even when the one item in it failed, so the
    /// item's own result decides. Already gone counts as done; no answer for it doesn't.
    nonisolated static func confirmDeleted<ID: Hashable>(_ id: ID, in results: [ID: Result<Void, any Error>]) throws {
        switch results[id] {
        case .success?:
            return
        case .failure(let error)?:
            if let code = (error as? CKError)?.code, code == .zoneNotFound || code == .unknownItem { return }
            throw error
        case nil:
            throw SharingError.incompleteSync
        }
    }

    /// Fetches the share so the participant list and "Invite" work after a relaunch.
    func loadShare() async {
        guard share == nil, let zoneID else { return }
        let session = self.session
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        let fetched = try? await database.record(for: id) as? CKShare
        guard self.session == session else { return }
        share = fetched
    }

    // MARK: Sync

    /// Sends this phone's new, changed and deleted payments (and the owner's plan).
    func upload(payments: [Payment], plan: SpendingPlan) async throws {
        guard var state, let zoneID else { return }
        let session = self.session
        let mine = Self.uploadCandidates(payments: payments, plan: plan, state: state)
        let changed = mine.filter { state.uploaded[$0.id] != CloudRecords.signature(of: $0) }
        // Delete remotely only what this phone actually deleted. Matching against
        // the current cycle instead would wipe everyone's history from the zone the
        // moment payday rolls the window forward, because last cycle's payments all
        // stop being "mine" at once.
        let removed = Self.removedPaymentIDs(uploaded: Set(state.uploaded.keys), payments: payments, joinedOn: state.joinedOn)

        let planSignature = CloudRecords.signature(of: plan)
        var saves: [(payment: Payment?, record: CKRecord)] = changed.map {
            ($0, CloudRecords.record(for: $0, addedBy: displayName, zoneID: zoneID))
        }
        if state.role == .owner, state.uploadedPlan != planSignature {
            saves.append((nil, CloudRecords.record(for: plan, name: state.planName, zoneID: zoneID)))
        }
        let deletes = removed.map { (id: $0, recordID: CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID)) }

        var incomplete = false
        for batch in Self.uploadBatches(saves: saves.count, deletes: deletes.count) {
            let result = try await database.modifyRecords(
                saving: saves[batch.saves].map(\.record),
                deleting: deletes[batch.deletes].map(\.recordID),
                savePolicy: .allKeys
            )

            // An awaited request may finish after the share was stopped or replaced.
            guard self.session == session, self.zoneID == zoneID else { throw SharingError.stopped }
            // Only what actually landed is recorded as uploaded. Marking a record
            // sent because the batch returned means a failure inside that batch is
            // never retried, and the other phone never sees that payment.
            for (payment, record) in saves[batch.saves] {
                guard let saved = result.saveResults[record.recordID], (try? saved.get()) != nil else {
                    incomplete = true
                    continue
                }
                if let payment {
                    state.uploaded[payment.id] = CloudRecords.signature(of: payment)
                } else {
                    state.uploadedPlan = planSignature
                }
            }
            for (id, recordID) in deletes[batch.deletes] {
                switch result.deleteResults[recordID] {
                case .some(.success): state.uploaded[id] = nil
                case .some(.failure(let error)) where (error as? CKError)?.code == .unknownItem:
                    // Already gone is the outcome we wanted.
                    state.uploaded[id] = nil
                default: incomplete = true
                }
            }
            // Kept batch by batch, so a later failure doesn't resend what landed.
            self.state = state
            saveState()
        }
        if incomplete { throw SharingError.incompleteSync }
    }

    static func uploadCandidates(payments: [Payment], plan: SpendingPlan, state: State) -> [Payment] {
        payments.filter {
            $0.kind != .move && $0.addedBy == nil && $0.date >= state.joinedOn
                && (plan.contains($0.date) || state.uploaded[$0.id] != nil)
        }
    }

    static func removedPaymentIDs(uploaded: Set<UUID>, payments: [Payment], joinedOn: Date) -> Set<UUID> {
        let eligible = Set(payments.filter { $0.addedBy == nil && $0.kind != .move && $0.date >= joinedOn }.map(\.id))
        return uploaded.subtracting(eligible)
    }

    struct UploadBatch: Equatable, Sendable {
        var saves: Range<Int>
        var deletes: Range<Int>
    }

    /// Saves first, then deletes, at most `maxBatchSize` of both in a request.
    nonisolated static func uploadBatches(saves: Int, deletes: Int) -> [UploadBatch] {
        var batches: [UploadBatch] = []
        var save = 0
        var delete = 0
        while save < saves || delete < deletes {
            let saveEnd = min(save + maxBatchSize, saves)
            let deleteEnd = min(delete + maxBatchSize - (saveEnd - save), deletes)
            batches.append(UploadBatch(saves: save..<saveEnd, deletes: delete..<deleteEnd))
            save = saveEnd
            delete = deleteEnd
        }
        return batches
    }

    /// Everything other people changed since the last sync.
    func download() async throws -> Changes {
        let session = self.session
        do {
            return try await download(since: state?.changeToken)
        } catch let error as CKError where error.code == .changeTokenExpired {
            // CloudKit no longer knows what changed since then: start over. The old
            // token stays saved until the result is, so a failure here starts over too.
            guard self.session == session else { throw SharingError.stopped }
            var changes = try await download(since: nil)
            changes.isEverything = changes.session != nil
            return changes
        }
    }

    private func download(since savedToken: Data?) async throws -> Changes {
        guard let state, let zoneID else { return Changes() }
        let session = self.session
        let userRecordName: String
        if let cached = currentUserRecordName {
            userRecordName = cached
        } else {
            userRecordName = try await container.userRecordID().recordName
            guard self.session == session, self.zoneID == zoneID else { throw SharingError.stopped }
            currentUserRecordName = userRecordName
        }
        var changes = Changes()
        var token = savedToken.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }

        do {
            var moreComing = true
            while moreComing {
                let batch = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
                for (_, result) in batch.modificationResultsByID {
                    let record = try result.get().record
                    // Your own uploads come back too; you already have them.
                    let creatorName = record.creatorUserRecordID?.recordName
                    let isMine = creatorName == CKCurrentUserDefaultName || creatorName == userRecordName
                    Self.add(record, isMine: isMine, role: state.role, to: &changes)
                }
                for deletion in batch.deletions where deletion.recordType == CloudRecords.paymentType {
                    guard let id = UUID(uuidString: deletion.recordID.recordName) else { continue }
                    changes.upserts.removeAll { $0.id == id }
                    changes.deletions.append(id)
                }
                token = batch.changeToken
                moreComing = batch.moreComing
            }
        } catch let error as CKError where [.zoneNotFound, .userDeletedZone, .unknownItem].contains(error.code) {
            if self.session == session { clear() }
            throw SharingError.stopped
        }

        guard self.session == session, self.zoneID == zoneID else { throw SharingError.stopped }
        changes.checkpoint = try token.map { try NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
        changes.session = session
        return changes
    }

    /// A record that failed to download is retried, but one that arrived and can't
    /// be read never will be readable. It is skipped, or sync would stop there for good.
    static func add(_ record: CKRecord, isMine: Bool, role: State.Role, to changes: inout Changes) {
        if record.recordType == CloudRecords.planType {
            if role == .participant, let plan = CloudRecords.plan(from: record) { changes.plan = plan }
        } else if record.recordType == CloudRecords.paymentType, !isMine {
            // Older clients uploaded private, one-sided moves. They
            // are intentionally excluded from shared budgets.
            if record["kind"] as? String == Payment.Kind.move.rawValue { return }
            guard let payment = CloudRecords.payment(from: record, remoteCardID: remoteCardID) else { return }
            changes.deletions.removeAll { $0 == payment.id }
            changes.upserts.removeAll { $0.id == payment.id }
            changes.upserts.append(payment)
        }
    }

    /// Called only after the local snapshot has been written successfully.
    func acknowledge(_ changes: Changes) throws {
        guard changes.session == session, var state else { throw SharingError.stopped }
        state.changeToken = changes.checkpoint
        self.state = state
        saveState()
        lastSynced = .now
    }

    /// Prevents overlapping syncs. A request during a sync is remembered and run after it.
    func beginSync() -> Bool {
        syncPhase.begin()
    }

    /// Returns true when changes arrived during the sync and another pass is needed.
    func endSync(error: (any Error)?) -> Bool {
        let again = syncPhase.end(succeeded: error == nil)
        lastError = error?.localizedDescription
        return again
    }

    func report(_ error: any Error) {
        lastError = error.localizedDescription
    }

    /// Drops the shared plan from this phone only. Nothing changes in iCloud.
    func forget() {
        guard isActive else { return }
        clear()
    }

    // MARK: Persistence

    private func clear() {
        session = UUID()
        currentUserRecordName = nil
        state = nil
        share = nil
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
    }

    private func saveState() {
        guard let state, let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: Self.stateKey)
    }

    private static func loadState() -> State? {
        guard let data = UserDefaults.standard.data(forKey: stateKey) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }
}
