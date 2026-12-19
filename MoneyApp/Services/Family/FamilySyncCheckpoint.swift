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

    func validate(spaceID: UUID) throws {
        try value.validate(in: spaceID)
        guard !systemFields.isEmpty, systemFields.count <= 64 * 1024 else {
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

    init(binding: FamilyZoneBinding, entries: [FamilyServerRecord]) throws {
        try binding.validate(spaceID: binding.spaceID)
        for entry in entries { try entry.validate(spaceID: binding.spaceID) }
        records = try FamilyRecordSet(spaceID: binding.spaceID, records: entries.map(\.value))
        systemFields = Dictionary(uniqueKeysWithValues: entries.map { ($0.value.key, $0.systemFields) })
        self.binding = binding
    }

    func validate() throws {
        try binding.validate(spaceID: records.spaceID)
        guard Set(records.records.keys) == Set(systemFields.keys),
              systemFields.values.allSatisfy({ !$0.isEmpty && $0.count <= 64 * 1024 }) else {
            throw FamilySyncQueueError.invalidServerFields
        }
    }

    func addingAcknowledged(_ entries: [FamilyServerRecord]) throws -> Self {
        var map = records.records
        var fields = systemFields
        for entry in entries {
            try entry.validate(spaceID: binding.spaceID)
            map[entry.value.key] = entry.value
            fields[entry.value.key] = entry.systemFields
        }
        return try Self(binding: binding, entries: map.values.map { record in
            guard let field = fields[record.key] else { throw FamilySyncQueueError.invalidServerFields }
            return FamilyServerRecord(value: record, systemFields: field)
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
    let items: [FamilyUploadItem]
}

enum FamilySyncQueueError: Error, Equatable, Sendable {
    case wrongZone
    case invalidServerFields
    case invalidCheckpoint
    case blocked
    case uploadInFlight
    case remoteRefreshRequired
    case batchTooLarge(Int)
    case wrongAttempt
    case incompleteAcknowledgement
    case notInitialized
    case alreadyInitialized
    case ownerMustStartEmpty
}

/// One durable checkpoint per Family zone. base is the last agreed record
/// version; desired is the complete local intent, including tombstones;
/// server is the last complete server state plus its actual change tags.
/// No physical record deletion or time-based merge.
struct FamilySyncCheckpoint: Codable, Equatable, Sendable {
    static let currentVersion = 1
    // Conservative v1 limit: never split a cross-record mutation into unsafe
    // CloudKit batches. Dependency-aware batching is a subsequent milestone.
    static let maxAtomicRecords = 100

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

    /// Only after a new owner zone has been provisioned and confirmed empty.
    static func owner(local: FamilyRecordSet, emptyServer: FamilyServerSnapshot) throws -> Self {
        try emptyServer.validate()
        guard emptyServer.binding.database == .ownerPrivate,
              emptyServer.binding.spaceID == local.spaceID else { throw FamilySyncQueueError.wrongZone }
        guard emptyServer.records.records.isEmpty else { throw FamilySyncQueueError.ownerMustStartEmpty }
        _ = try FamilyRecordCodec.snapshot(from: local)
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
            guard attempt.binding == binding, !attempt.items.isEmpty,
                  attempt.items.count <= Self.maxAtomicRecords,
                  Set(attempt.items.map { $0.value.key }).count == attempt.items.count,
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
        desired = next
    }

    /// All pending changes go in one zone-atomic attempt; oversized edits are
    /// intentionally paused rather than partially publishing a broken ledger.
    mutating func prepareUpload() throws -> FamilyUploadAttempt? {
        guard blocked == nil else { throw FamilySyncQueueError.blocked }
        guard inFlight == nil else { throw FamilySyncQueueError.uploadInFlight }
        guard !requiresRemoteRefresh else { throw FamilySyncQueueError.remoteRefreshRequired }
        let pending = desired.records.values.filter { server.records.records[$0.key] != $0 }
            .sorted { $0.key.recordName < $1.key.recordName }
        guard !pending.isEmpty else { return nil }
        guard pending.count <= Self.maxAtomicRecords else { throw FamilySyncQueueError.batchTooLarge(pending.count) }
        let attempt = FamilyUploadAttempt(id: UUID(), binding: binding, items: pending.map {
            FamilyUploadItem(value: $0, previousSystemFields: server.systemFields[$0.key])
        })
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
        let received = try FamilyServerSnapshot(binding: binding, entries: saved)
        guard received.records.records == Dictionary(uniqueKeysWithValues: attempt.items.map { ($0.value.key, $0.value) }) else {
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
    }

    private mutating func reconcile(preservingLocal ledger: FamilyLedgerStorage.Opened) throws -> MoneySnapshot? {
        guard ledger.spaceID == binding.spaceID else { throw FamilySyncQueueError.wrongZone }
        do {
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
