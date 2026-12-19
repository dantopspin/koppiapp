import Foundation

/// This Family-only envelope intentionally co-locates the financial snapshot,
/// common merge base, server versions, pending intent and frozen upload attempt.
/// Separate snapshot/checkpoint files would allow an interrupted commit to
/// acknowledge money that was never persisted (or replay a removed payment).
/// There are no production callers yet; the earlier development-only
/// MoneySnapshot layout is not automatically migrated or overwritten.
actor FamilyLedgerStorage {
    static let documentName = "family-ledger-v1.json"
    private static let maxDocumentBytes = 128 * 1024 * 1024

    struct Revision: Hashable, Sendable {
        fileprivate let scope: FamilySpaceScope
        fileprivate let token: UUID
    }

    struct Opened: Sendable {
        let snapshot: MoneySnapshot
        let revision: Revision
        let checkpoint: FamilySyncCheckpoint?
        var spaceID: UUID { revision.scope.spaceID }
        var accountBinding: String { revision.scope.storageBinding }

        fileprivate init(snapshot: MoneySnapshot, revision: Revision, checkpoint: FamilySyncCheckpoint?) {
            self.snapshot = snapshot
            self.revision = revision
            self.checkpoint = checkpoint
        }
    }

    struct PreparedUpload: Sendable {
        let attempt: FamilyUploadAttempt
        let opened: Opened
    }

    enum StorageError: Error, Equatable {
        case closed
        case alreadyExists
        case notFound
        case erased
        case recoveryRequired
        case newerSchema(Int)
        case staleRevision
        case invalidSnapshot
        case oversizedDocument
    }

    private struct Document: Codable, Sendable {
        let version: Int
        let spaceID: UUID
        let accountBinding: String
        var snapshot: MoneySnapshot
        var checkpoint: FamilySyncCheckpoint?
    }

    private let scope: FamilySpaceScope
    private let directory: URL
    private let writeDocument: @Sendable (Data, URL) throws -> Void
    private var currentRevision: Revision?
    private var current: Document?
    private var closed = false

    init(scope: FamilySpaceScope, root: URL = FamilySpaceScope.defaultRoot,
         writeDocument: @escaping @Sendable (Data, URL) throws -> Void = { bytes, url in
             try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
         }) {
        self.scope = scope
        self.directory = scope.ledgerDirectory(in: root)
        self.writeDocument = writeDocument
    }

    private var fileURL: URL { directory.appending(path: Self.documentName) }

    /// Explicit new owner ledger. Never clone Personal data or bootstrap a
    /// participant by creating a blank plan.
    func createEmpty(currencyCode: String, now: Date, calendar: Calendar) throws -> Opened {
        try requireFreshDirectory()
        let snapshot = MoneySnapshot.empty(currencyCode: currencyCode, now: now, calendar: calendar)
        return try persist(Document(version: 1, spaceID: scope.spaceID,
                                    accountBinding: scope.storageBinding, snapshot: snapshot, checkpoint: nil))
    }

    /// Join only after authorization and a verified complete initial fetch.
    func createJoined(remote: FamilyServerSnapshot) throws -> Opened {
        try requireOpen()
        guard remote.binding.spaceID == scope.spaceID else { throw FamilySyncQueueError.wrongZone }
        let checkpoint = try FamilySyncCheckpoint.joining(remote: remote)
        let snapshot = try FamilyRecordCodec.snapshot(from: remote.records)
        try requireFreshDirectory()
        return try persist(Document(version: 1, spaceID: scope.spaceID,
                                    accountBinding: scope.storageBinding, snapshot: snapshot, checkpoint: checkpoint))
    }

    /// A new device owned by the same verified iCloud account restores the
    /// full remote ledger; never treats an absent cache as a new space.
    func createRestoredOwner(remote: FamilyServerSnapshot) throws -> Opened {
        try requireOpen()
        guard remote.binding.spaceID == scope.spaceID else { throw FamilySyncQueueError.wrongZone }
        let checkpoint = try FamilySyncCheckpoint.restoringOwner(remote: remote)
        let snapshot = try FamilyRecordCodec.snapshot(from: remote.records)
        try requireFreshDirectory()
        return try persist(Document(version: 1, spaceID: scope.spaceID,
                                    accountBinding: scope.storageBinding, snapshot: snapshot, checkpoint: checkpoint))
    }

    /// No automatic rollback to an older sync checkpoint: stale recovery could
    /// resurrect a tombstone or resend a transaction already sent to CloudKit.
    func openExisting() throws -> Opened {
        try requireOpen()
        currentRevision = nil
        current = nil
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path())
        } catch CocoaError.fileReadNoSuchFile { throw StorageError.notFound }
        catch CocoaError.fileNoSuchFile { throw StorageError.notFound }
        guard names.contains(Self.documentName) else {
            if names.isEmpty { throw StorageError.notFound }
            throw StorageError.recoveryRequired
        }
        let document: Document
        do {
            let bytes = try Data(contentsOf: fileURL)
            guard bytes.count <= Self.maxDocumentBytes else { throw StorageError.oversizedDocument }
            // Detect a newer envelope before decoding its unknown layout.
            struct VersionProbe: Decodable { let version: Int }
            let probe = try JSONDecoder().decode(VersionProbe.self, from: bytes)
            guard probe.version == 1 else { throw StorageError.newerSchema(probe.version) }
            document = try JSONDecoder().decode(Document.self, from: bytes)
            try validate(document)
        } catch let error as StorageError { throw error }
        catch let error as MoneySnapshot.TooNew { throw StorageError.newerSchema(error.version) }
        catch { throw StorageError.recoveryRequired }
        // Force refresh before preparing a NEW attempt after a relaunch. A
        // frozen in-flight attempt must be recovered from remote instead.
        var resumed = document
        if var checkpoint = resumed.checkpoint {
            checkpoint.resumed()
            resumed.checkpoint = checkpoint
            if resumed.checkpoint != document.checkpoint { return try persist(resumed) }
        }
        return opened(resumed)
    }

    /// Read the current committed view without reopening or replacing its revision.
    func currentView() throws -> Opened {
        try currentOpened(requireCurrent())
    }

    /// Persist a ledger edit and its new outbox intent in the same replacement.
    func commit(_ snapshot: MoneySnapshot, expecting revision: Revision) throws -> Opened {
        var document = try requireCurrent(expecting: revision)
        try validateSnapshot(snapshot, preserving: document.snapshot)
        if var checkpoint = document.checkpoint {
            let projected = try FamilyRecordCodec.project(
                Opened(snapshot: snapshot, revision: revision, checkpoint: checkpoint),
                previousLocal: checkpoint.desired
            )
            try checkpoint.replaceLocal(projected)
            document.checkpoint = checkpoint
        }
        document.snapshot = snapshot
        return try persist(document)
    }

    /// Called only for a fresh, confirmed-empty owner CloudKit zone. Existing
    /// participant or previously synced zones may never be initialized as new.
    func startOwnerSync(emptyServer: FamilyServerSnapshot, expecting revision: Revision) throws -> Opened {
        var document = try requireCurrent(expecting: revision)
        guard document.checkpoint == nil else { throw FamilySyncQueueError.alreadyInitialized }
        let projection = try FamilyRecordCodec.project(Opened(snapshot: document.snapshot, revision: revision, checkpoint: nil))
        document.checkpoint = try FamilySyncCheckpoint.owner(local: projection, emptyServer: emptyServer)
        return try persist(document)
    }

    /// Returns a frozen upload only AFTER its attempt is durably recorded.
    /// The transport must send this exact attempt atomically in its one zone.
    func prepareUpload(expecting revision: Revision) throws -> PreparedUpload? {
        var document = try requireCurrent(expecting: revision)
        guard var checkpoint = document.checkpoint else { throw FamilySyncQueueError.notInitialized }
        guard let attempt = try checkpoint.prepareUpload() else { return nil }
        document.checkpoint = checkpoint
        return PreparedUpload(attempt: attempt, opened: try persist(document))
    }

    /// Acknowledgement is keyed to the durable attempt, not to the old view
    /// revision, so an edit made while the upload was in flight is preserved.
    func acknowledgeUpload(attemptID: UUID, saved: [FamilyServerRecord]) throws -> Opened {
        var document = try requireCurrent()
        guard var checkpoint = document.checkpoint else { throw FamilySyncQueueError.notInitialized }
        let candidate = try checkpoint.acknowledge(attemptID: attemptID, saved: saved, preservingLocal: currentOpened(document))
        return try persistReconciliation(document: &document, checkpoint: checkpoint, candidate: candidate)
    }

    func recoverUpload(attemptID: UUID, remote: FamilyServerSnapshot) throws -> Opened {
        var document = try requireCurrent()
        guard var checkpoint = document.checkpoint else { throw FamilySyncQueueError.notInitialized }
        let candidate = try checkpoint.recoverUpload(attemptID: attemptID, remote: remote, preservingLocal: currentOpened(document))
        return try persistReconciliation(document: &document, checkpoint: checkpoint, candidate: candidate)
    }

    /// Keep decision, evidence, validated candidate and pending intent in the
    /// same replacement. A failed write leaves the blocked original intact.
    func resolveReview(expecting revision: Revision, remote: FamilyServerSnapshot,
                       reviewedHead: UUID, choices: [FamilyRecordKey: FamilyResolutionChoice]) throws -> Opened {
        var document = try requireCurrent(expecting: revision)
        guard var checkpoint = document.checkpoint else { throw FamilySyncQueueError.notInitialized }
        let candidate = try checkpoint.resolveReview(remote: remote, reviewedHead: reviewedHead,
            choices: choices, preservingLocal: currentOpened(document))
        return try persistReconciliation(document: &document, checkpoint: checkpoint, candidate: candidate)
    }

    func acceptRemote(_ remote: FamilyServerSnapshot) throws -> Opened {
        var document = try requireCurrent()
        guard var checkpoint = document.checkpoint else { throw FamilySyncQueueError.notInitialized }
        let candidate = try checkpoint.acceptRemote(remote, preservingLocal: currentOpened(document))
        return try persistReconciliation(document: &document, checkpoint: checkpoint, candidate: candidate)
    }

    /// The coordinator must close this actor on revocation/account switch,
    /// revoke stale UI readers and cancel transport tasks as well. This alone
    /// is not CloudKit authorization or a secure erase of an exported copy.
    func close() {
        closed = true
        currentRevision = nil
        current = nil
    }

    private func requireOpen() throws {
        guard !closed else { throw StorageError.closed }
    }

    private func requireFreshDirectory() throws {
        try requireOpen()
        guard currentRevision == nil else { throw StorageError.alreadyExists }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path())
        guard names.isEmpty else {
            if names.contains(Self.documentName) {
                // An unreadable or newer document is a recovery error, not
                // authorization to replace it with an empty ledger.
                let bytes = try Data(contentsOf: fileURL)
                if let probe = try? JSONDecoder().decode(Document.self, from: bytes),
                   (try? validate(probe)) != nil { throw StorageError.alreadyExists }
            }
            throw StorageError.recoveryRequired
        }
    }

    private func requireCurrent(expecting revision: Revision? = nil) throws -> Document {
        try requireOpen()
        guard let document = current, let active = currentRevision else { throw StorageError.staleRevision }
        if let revision, revision != active || revision.scope != scope { throw StorageError.staleRevision }
        return document
    }

    private func currentOpened(_ document: Document) throws -> Opened {
        guard let revision = currentRevision else { throw StorageError.staleRevision }
        return Opened(snapshot: document.snapshot, revision: revision, checkpoint: document.checkpoint)
    }

    private func opened(_ document: Document) -> Opened {
        let revision = Revision(scope: scope, token: UUID())
        currentRevision = revision
        current = document
        return Opened(snapshot: document.snapshot, revision: revision, checkpoint: document.checkpoint)
    }

    private func persistReconciliation(
        document: inout Document, checkpoint: FamilySyncCheckpoint, candidate: MoneySnapshot?
    ) throws -> Opened {
        if let candidate {
            try validateSnapshot(candidate, preserving: document.snapshot)
            document.snapshot = candidate
        }
        document.checkpoint = checkpoint
        // If blocked, keep the previous valid financial snapshot along with
        // the full conflict evidence, not a partial merge.
        return try persist(document)
    }

    private func persist(_ document: Document) throws -> Opened {
        try validate(document)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(document)
        guard data.count <= Self.maxDocumentBytes else { throw StorageError.oversizedDocument }
        try writeDocument(data, fileURL)
        return opened(document)
    }

    private func validate(_ document: Document) throws {
        guard document.version == 1 else { throw StorageError.newerSchema(document.version) }
        guard document.spaceID == scope.spaceID, document.accountBinding == scope.storageBinding else {
            throw StorageError.recoveryRequired
        }
        try validateSnapshot(document.snapshot)
        if let checkpoint = document.checkpoint {
            try checkpoint.validate(spaceID: scope.spaceID)
            let temporary = Opened(snapshot: document.snapshot, revision: Revision(scope: scope, token: UUID()), checkpoint: checkpoint)
            // Refuse any inconsistent pair rather than allowing the queue to
            // acknowledge changes that are not actually in the local ledger.
            guard try FamilyRecordCodec.project(temporary, previousLocal: checkpoint.desired) == checkpoint.desired else {
                throw FamilySyncQueueError.invalidCheckpoint
            }
        }
    }

    private func validateSnapshot(_ snapshot: MoneySnapshot, preserving prior: MoneySnapshot? = nil) throws {
        do { try FamilyRecordCodec.validate(snapshot) }
        catch { throw StorageError.invalidSnapshot }
        if let prior {
            guard Set(prior.deletedPaymentIDs).isSubset(of: Set(snapshot.deletedPaymentIDs)),
                  Set(prior.deletedStatementIdentities).isSubset(of: Set(snapshot.deletedStatementIdentities)) else {
                throw StorageError.invalidSnapshot
            }
        }
    }
}
