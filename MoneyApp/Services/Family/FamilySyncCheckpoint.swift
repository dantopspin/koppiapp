import Foundation

/// Database identity is independent of StoreKit or display-name identity.
/// The transport must verify account, zone ownership and CKShare membership.
struct FamilyZoneBinding: Codable, Equatable, Sendable {
    enum Database: String, Codable, Equatable, Sendable { case ownerPrivate, participantShared }
    let spaceID: UUID
    let database: Database
    let ownerRecordName: String

    func validate(spaceID expected: UUID) throws {
        guard spaceID == expected, !ownerRecordName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FamilySyncQueueError.wrongZone
        }
    }
}

struct FamilyServerRecord: Codable, Equatable, Sendable {
    let value: FamilyRecord
    let systemFields: Data
    /// Transport-only token on the plan. Never participates in semantic merge.
    let ledgerHead: UUID?

    init(value: FamilyRecord, systemFields: Data, ledgerHead: UUID? = nil) {
        self.value = value
        self.systemFields = systemFields
        self.ledgerHead = ledgerHead
    }

    func validate(spaceID: UUID) throws {
        try value.validate(in: spaceID)
        guard (value.key == .plan) == (ledgerHead != nil),
              !systemFields.isEmpty, systemFields.count <= 64 * 1024 else {
            throw FamilySyncQueueError.invalidServerFields
        }
    }
}

/// A COMPLETE authoritative zone snapshot. The CKSyncEngine adapter must
/// assemble deltas, detect physical deletions and distinguish partial fetches
/// from completed fetches before constructing this value.
struct FamilyServerSnapshot: Codable, Equatable, Sendable {
    let binding: FamilyZoneBinding
    let records: FamilyRecordSet
    let systemFields: [FamilyRecordKey: Data]
    let ledgerHead: UUID?

    init(binding: FamilyZoneBinding, entries: [FamilyServerRecord]) throws {
        try binding.validate(spaceID: binding.spaceID)
        for entry in entries { try entry.validate(spaceID: binding.spaceID) }
        records = try FamilyRecordSet(spaceID: binding.spaceID, records: entries.map(\.value))
        systemFields = Dictionary(uniqueKeysWithValues: entries.map { ($0.value.key, $0.systemFields) })
        self.binding = binding
        ledgerHead = entries.first(where: { $0.value.key == .plan })?.ledgerHead
        try validate()
    }

    func validate() throws {
        try binding.validate(spaceID: records.spaceID)
        let hasPlan = records.records[.plan] != nil
        guard (records.records.isEmpty ? ledgerHead == nil : (hasPlan && ledgerHead != nil)),
              Set(records.records.keys) == Set(systemFields.keys),
              systemFields.values.allSatisfy({ !$0.isEmpty && $0.count <= 64 * 1024 }) else {
            throw FamilySyncQueueError.invalidServerFields
        }
    }

    func addingAcknowledged(_ entries: [FamilyServerRecord]) throws -> Self {
        var map = records.records
        var fields = systemFields
        var head = ledgerHead
        for entry in entries {
            try entry.validate(spaceID: binding.spaceID)
            map[entry.value.key] = entry.value
            fields[entry.value.key] = entry.systemFields
            if entry.value.key == .plan { head = entry.ledgerHead }
        }
        return try Self(binding: binding, entries: map.values.map { record in
            guard let field = fields[record.key] else { throw FamilySyncQueueError.invalidServerFields }
            return FamilyServerRecord(value: record, systemFields: field, ledgerHead: record.key == .plan ? head : nil)
        })
    }
}

struct FamilyUploadItem: Codable, Equatable, Sendable {
    let value: FamilyRecord
    let previousSystemFields: Data?
}

/// A frozen attempt. Persist BEFORE giving it to CloudKit. If its response is
/// lost, reconcile it against a complete remote fetch before attempting again.
struct FamilyUploadAttempt: Codable, Equatable, Sendable {
    let id: UUID
    let binding: FamilyZoneBinding
    let previousLedgerHead: UUID?
    let items: [FamilyUploadItem]

    /// The fresh head is the attempt ID, committed with the plan.
    func validateGuard(maxRecords: Int = FamilyBatchBudget.maxAtomicRecords) throws {
        guard !items.isEmpty, Set(items.map { $0.value.key }).count == items.count,
              let plan = items.first(where: { $0.value.key == .plan }),
              (plan.previousSystemFields != nil) == (previousLedgerHead != nil),
              previousLedgerHead != id else { throw FamilySyncQueueError.invalidCheckpoint }
        for item in items { try item.value.validate(in: binding.spaceID) }
        try FamilyBatchBudget.validate(items, maxRecords: maxRecords)
    }
}

/// Client admission limits, not a claim about CloudKit server quotas.
enum FamilyBatchBudget {
    static let maxAtomicRecords = 100
    /// Headroom for reviewed conflict resolution commits (within CloudKit's
    /// per-request ceiling) so a full offline queue + conflicts cannot deadlock.
    static let maxResolutionAtomicRecords = 250
    static let maxRecordPayloadBytes = 512 * 1024
    static let maxEstimatedRequestBytes = 1 * 1024 * 1024
    private static let perRecordAllowance = 4 * 1024

    static func validate(_ items: [FamilyUploadItem], maxRecords: Int = maxAtomicRecords) throws {
        guard items.count <= maxRecords else {
            throw FamilySyncQueueError.batchTooLarge(items.count)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var total = 0
        for item in items {
            let bytes = try encoder.encode(item.value).count
            guard bytes <= maxRecordPayloadBytes else {
                throw FamilySyncQueueError.recordTooLarge
            }
            let systemBytes = item.previousSystemFields?.count ?? 0
            guard systemBytes <= 64 * 1024 else { throw FamilySyncQueueError.invalidServerFields }
            total += bytes + systemBytes + perRecordAllowance
            guard total <= maxEstimatedRequestBytes else {
                throw FamilySyncQueueError.batchBytesTooLarge
            }
        }
    }
}

/// Choices are explicit and do not invent financial values. A repair that
/// needs a new amount or a new identity is a separate reviewed mutation.
enum FamilyResolutionChoice: String, Codable, Equatable, Sendable {
    case keepLocal, keepRemote, tombstone
}

/// Retain the most recent explicit decision and its original evidence in
/// the same durable checkpoint. This is not an append-only audit history.
struct FamilyResolutionReceipt: Codable, Equatable, Sendable {
    let reviewedHead: UUID
    let choices: [FamilyRecordKey: FamilyResolutionChoice]
    let originalEvidence: [FamilyRecordSetMerge.Conflict]
}

enum FamilySyncQueueError: LocalizedError, Equatable, Sendable {
    case wrongZone
    case invalidServerFields
    case invalidCheckpoint
    case blocked
    case uploadInFlight
    case remoteRefreshRequired
    case batchTooLarge(Int)
    case batchBytesTooLarge
    case recordTooLarge
    case staleReview
    case invalidResolution
    case unguardedRemoteChange
    case wrongAttempt
    case incompleteAcknowledgement
    case notInitialized
    case alreadyInitialized
    case ownerMustStartEmpty

    var errorDescription: String? {
        switch self {
        case .batchTooLarge, .batchBytesTooLarge:
            String(localized: "Family has too many changes waiting. Sync before making more edits.", table: "FamilyUI")
        case .recordTooLarge:
            String(localized: "This Family record is too large to sync. Shorten it and try again.", table: "FamilyUI")
        case .blocked, .invalidResolution:
            String(localized: "Review conflicting Family changes before continuing.", table: "FamilyUI")
        case .staleReview:
            String(localized: "Family changed during review. Refresh and review again.", table: "FamilyUI")
        default:
            String(localized: "Could not verify Family spaces. Try again.", table: "FamilyUI")
        }
    }
}

/// One durable checkpoint per Family zone. base is the last agreed record
/// version; desired is the complete local intent, including tombstones;
/// server is the last complete server state plus its actual change tags.
/// No physical record deletion or time-based merge.
struct FamilySyncCheckpoint: Codable, Equatable, Sendable {
    // v2 requires the common plan guard. Do not reopen unguarded v1 caches.
    static let currentVersion = 2
    static let maxAtomicRecords = FamilyBatchBudget.maxAtomicRecords

    enum Block: Codable, Equatable, Sendable {
        case recordConflicts([FamilyRecordSetMerge.Conflict])
        case invalidCandidate(FamilyRecordError)
    }

    let version: Int
    let binding: FamilyZoneBinding
    private(set) var base: FamilyRecordSet
    private(set) var desired: FamilyRecordSet
    private(set) var server: FamilyServerSnapshot
    private(set) var inFlight: FamilyUploadAttempt?
    private(set) var blocked: Block?
    private(set) var requiresRemoteRefresh: Bool
    private(set) var lastResolution: FamilyResolutionReceipt? = nil

    /// Only after a new owner zone has been provisioned and confirmed empty.
    static func owner(local: FamilyRecordSet, emptyServer: FamilyServerSnapshot) throws -> Self {
        try emptyServer.validate()
        guard emptyServer.binding.database == .ownerPrivate,
              emptyServer.binding.spaceID == local.spaceID else { throw FamilySyncQueueError.wrongZone }
        guard emptyServer.records.records.isEmpty else { throw FamilySyncQueueError.ownerMustStartEmpty }
        _ = try FamilyRecordCodec.snapshot(from: local)
        try FamilyBatchBudget.validate(pendingItems(desired: local, server: emptyServer))
        return Self(version: currentVersion, binding: emptyServer.binding,
                    base: emptyServer.records, desired: local, server: emptyServer,
                    inFlight: nil, blocked: nil, requiresRemoteRefresh: false)
    }

    /// A participant bootstraps directly from remote; never uploads a new blank plan.
    static func joining(remote: FamilyServerSnapshot) throws -> Self {
        try remote.validate()
        guard remote.binding.database == .participantShared else { throw FamilySyncQueueError.wrongZone }
        _ = try FamilyRecordCodec.snapshot(from: remote.records)
        return Self(version: currentVersion, binding: remote.binding,
                    base: remote.records, desired: remote.records, server: remote,
                    inFlight: nil, blocked: nil, requiresRemoteRefresh: false)
    }

    /// Same-owner restoration uses the complete server snapshot as its base.
    /// It cannot seed or upload a blank ledger on a clean install.
    static func restoringOwner(remote: FamilyServerSnapshot) throws -> Self {
        try remote.validate()
        guard remote.binding.database == .ownerPrivate else { throw FamilySyncQueueError.wrongZone }
        _ = try FamilyRecordCodec.snapshot(from: remote.records)
        return Self(version: currentVersion, binding: remote.binding,
                    base: remote.records, desired: remote.records, server: remote,
                    inFlight: nil, blocked: nil, requiresRemoteRefresh: false)
    }

    func validate(spaceID: UUID) throws {
        guard version == Self.currentVersion,
              base.spaceID == spaceID, desired.spaceID == spaceID,
              server.binding == binding else { throw FamilySyncQueueError.invalidCheckpoint }
        try binding.validate(spaceID: spaceID)
        try server.validate()
        _ = try FamilyRecordCodec.snapshot(from: desired)
        if let attempt = inFlight {
            try attempt.validateGuard(maxRecords: uploadRecordLimit)
            guard attempt.binding == binding,
                  attempt.previousLedgerHead == server.ledgerHead,
                  blocked == nil, !requiresRemoteRefresh else {
                throw FamilySyncQueueError.invalidCheckpoint
            }
            for item in attempt.items {
                try item.value.validate(in: spaceID)
                // During an attempt no remote fetch is applied. Its system
                // fields must match the durable server version at preparation.
                guard item.previousSystemFields == server.systemFields[item.value.key],
                      desired.records[item.value.key] != nil else {
                    throw FamilySyncQueueError.invalidCheckpoint
                }
            }
        }
    }

    var pendingCount: Int {
        desired.records.values.filter { server.records.records[$0.key] != $0 }.count
    }

    mutating func replaceLocal(_ next: FamilyRecordSet) throws {
        guard blocked == nil else { throw FamilySyncQueueError.blocked }
        guard next.spaceID == binding.spaceID else { throw FamilySyncQueueError.wrongZone }
        for (key, prior) in desired.records {
            guard let replacement = next.records[key],
                  !prior.body.isTombstone || replacement.body.isTombstone else {
                throw FamilyRecordError.inconsistentDeletion
            }
        }
        _ = try FamilyRecordCodec.snapshot(from: next)
        // Reject new over-capacity mutations BEFORE durable local success.
        try FamilyBatchBudget.validate(Self.pendingItems(desired: next, server: server))
        desired = next
    }

    /// The unchanged plan is also transmitted, using its server change tag.
    private static func pendingItems(desired: FamilyRecordSet,
                                     server: FamilyServerSnapshot) throws -> [FamilyUploadItem] {
        var pending = desired.records.values.filter { server.records.records[$0.key] != $0 }
        guard !pending.isEmpty else { return [] }
        guard let plan = desired.records[.plan] else { throw FamilySyncQueueError.invalidCheckpoint }
        if !pending.contains(where: { $0.key == .plan }) { pending.append(plan) }
        return pending.sorted { $0.key.recordName < $1.key.recordName }.map {
            FamilyUploadItem(value: $0, previousSystemFields: server.systemFields[$0.key])
        }
    }

    private var uploadRecordLimit: Int {
        lastResolution != nil ? FamilyBatchBudget.maxResolutionAtomicRecords : FamilyBatchBudget.maxAtomicRecords
    }

    func checkUploadCapacity() throws {
        try FamilyBatchBudget.validate(Self.pendingItems(desired: desired, server: server), maxRecords: uploadRecordLimit)
    }

    /// All pending changes go in one zone-atomic attempt; oversized edits are
    /// intentionally paused rather than partially publishing a broken ledger.
    mutating func prepareUpload() throws -> FamilyUploadAttempt? {
        guard blocked == nil else { throw FamilySyncQueueError.blocked }
        guard inFlight == nil else { throw FamilySyncQueueError.uploadInFlight }
        guard !requiresRemoteRefresh else { throw FamilySyncQueueError.remoteRefreshRequired }
        let pending = try Self.pendingItems(desired: desired, server: server)
        guard !pending.isEmpty else { return nil }
        let attempt = FamilyUploadAttempt(id: UUID(), binding: binding,
                                          previousLedgerHead: server.ledgerHead, items: pending)
        try attempt.validateGuard(maxRecords: uploadRecordLimit)
        inFlight = attempt
        return attempt
    }

    /// Exactly the prepared batch must be acknowledged. Never erase the
    /// attempt on partial success, failed saves, or a mismatched response.
    mutating func acknowledge(
        attemptID: UUID, saved: [FamilyServerRecord],
        preservingLocal ledger: FamilyLedgerStorage.Opened
    ) throws -> MoneySnapshot? {
        guard let attempt = inFlight, attempt.id == attemptID else { throw FamilySyncQueueError.wrongAttempt }
        guard saved.count == attempt.items.count,
              saved.first(where: { $0.value.key == .plan })?.ledgerHead == attempt.id else {
            throw FamilySyncQueueError.incompleteAcknowledgement
        }
        let received = try FamilyServerSnapshot(binding: binding, entries: saved)
        guard received.ledgerHead == attempt.id,
              received.records.records == Dictionary(uniqueKeysWithValues: attempt.items.map { ($0.value.key, $0.value) }) else {
            throw FamilySyncQueueError.incompleteAcknowledgement
        }
        // Advance common base to what actually landed, not the possibly newer
        // local edit. This is essential when an edit occurs during the upload.
        let updated = try server.addingAcknowledged(saved)
        var next = self
        next.server = updated
        next.base = try Self.replacing(base, with: saved.map(\.value))
        next.inFlight = nil
        next.requiresRemoteRefresh = true
        let candidate = try next.reconcile(preservingLocal: ledger)
        self = next
        return candidate
    }

    /// A complete verified refetch is required after a lost/ambiguous response.
    /// Exact matches are known intermediate versions (even if another member
    /// independently wrote identical data). Other keys retain their base; they
    /// may be retried or conflict. No blind replay or assuming a batch failed.
    mutating func recoverUpload(
        attemptID: UUID, remote: FamilyServerSnapshot,
        preservingLocal ledger: FamilyLedgerStorage.Opened
    ) throws -> MoneySnapshot? {
        guard let attempt = inFlight, attempt.id == attemptID else { throw FamilySyncQueueError.wrongAttempt }
        try check(remote, ledger: ledger)
        // If our head is still current, every item must have landed together.
        // A newer head may supersede the attempt: only exact observed versions
        // are known intermediates, never guess at other changed items.
        if remote.ledgerHead == attempt.id {
            guard attempt.items.allSatisfy({ remote.records.records[$0.value.key] == $0.value }) else {
                throw FamilySyncQueueError.incompleteAcknowledgement
            }
        }
        var next = self
        let observed = attempt.items.compactMap { item in
            remote.records.records[item.value.key] == item.value ? item.value : nil
        }
        next.base = try Self.replacing(base, with: observed)
        next.server = remote
        next.inFlight = nil
        next.requiresRemoteRefresh = false
        let candidate = try next.reconcile(preservingLocal: ledger)
        self = next
        return candidate
    }

    mutating func acceptRemote(
        _ remote: FamilyServerSnapshot, preservingLocal ledger: FamilyLedgerStorage.Opened
    ) throws -> MoneySnapshot? {
        guard inFlight == nil else { throw FamilySyncQueueError.uploadInFlight }
        try check(remote, ledger: ledger)
        var next = self
        next.server = remote
        next.requiresRemoteRefresh = false
        let candidate = try next.reconcile(preservingLocal: ledger)
        self = next
        return candidate
    }

    /// This path is distinct from ordinary edits and never sends. The caller
    /// must verify current authorization and fetch a complete new remote
    /// snapshot. A stale review cannot decide a newer ledger.
    mutating func resolveReview(
        remote: FamilyServerSnapshot, reviewedHead: UUID,
        choices: [FamilyRecordKey: FamilyResolutionChoice],
        preservingLocal ledger: FamilyLedgerStorage.Opened
    ) throws -> MoneySnapshot {
        guard blocked != nil, inFlight == nil,
              server.ledgerHead == reviewedHead,
              remote.ledgerHead == reviewedHead,
              remote.records == server.records else { throw FamilySyncQueueError.staleReview }
        try check(remote, ledger: ledger)
        let (records, snapshot, evidence) = try FamilyRecordSetMerge.resolveReview(
            base: base, local: desired, remote: remote.records, choices: choices, preservingLocal: ledger)
        try FamilyBatchBudget.validate(Self.pendingItems(desired: records, server: remote),
                                       maxRecords: FamilyBatchBudget.maxResolutionAtomicRecords)
        var next = self
        next.desired = records
        next.server = remote
        next.base = remote.records
        next.blocked = nil
        next.requiresRemoteRefresh = false
        next.lastResolution = FamilyResolutionReceipt(reviewedHead: reviewedHead,
            choices: choices, originalEvidence: evidence)
        self = next
        return snapshot
    }

    /// After restart ensure current server evidence precedes a new send.
    /// Existing in-flight attempts must take the recovery path instead.
    mutating func resumed() {
        if inFlight == nil { requiresRemoteRefresh = true }
    }

    private func check(_ remote: FamilyServerSnapshot, ledger: FamilyLedgerStorage.Opened) throws {
        try remote.validate()
        guard remote.binding == binding, ledger.spaceID == binding.spaceID else {
            throw FamilySyncQueueError.wrongZone
        }
        if remote.ledgerHead == server.ledgerHead, remote.records != server.records {
            throw FamilySyncQueueError.unguardedRemoteChange
        }
        if server.ledgerHead != nil, remote.ledgerHead == nil {
            throw FamilySyncQueueError.unguardedRemoteChange
        }
    }

    private mutating func reconcile(preservingLocal ledger: FamilyLedgerStorage.Opened) throws -> MoneySnapshot? {
        guard ledger.spaceID == binding.spaceID else { throw FamilySyncQueueError.wrongZone }
        do {
            if !server.records.records.isEmpty {
                // Do not silently "repair" a malformed server ledger by
                // accidentally combining it with unsent local edits.
                _ = try FamilyRecordCodec.snapshot(from: server.records)
            }
            switch try FamilyRecordSetMerge.resolve(base: base, local: desired, remote: server.records, preservingLocal: ledger) {
            case .merged(let merged, let snapshot):
                desired = merged
                // All known remote versions now form the common merge base.
                base = server.records
                blocked = nil
                return snapshot
            case .conflicts(let conflicts):
                blocked = .recordConflicts(conflicts)
                return nil
            }
        } catch let error as FamilyRecordError {
            // Persist full base/local/server evidence and preserve the last
            // valid financial snapshot. Review is required before uploads.
            blocked = .invalidCandidate(error)
            return nil
        }
    }

    private static func replacing(_ previous: FamilyRecordSet, with values: [FamilyRecord]) throws -> FamilyRecordSet {
        var merged = previous.records
        for value in values { merged[value.key] = value }
        return try FamilyRecordSet(spaceID: previous.spaceID, records: Array(merged.values))
    }
}
