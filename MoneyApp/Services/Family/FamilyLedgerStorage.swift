import Foundation

/// Additive, disabled-by-integration local storage prototype. Reuses the
/// personal snapshot's encoding, validation, atomic write and recovery rules,
/// but never its default directory or writer.
///
/// The future Family session coordinator must own exactly one instance per
/// opened ledger, authorize CloudKit membership before opening it, and close
/// it on account changes/revocation. Do not wire MoneyStore.shared to this
/// repository or use it for unvalidated remote records.
actor FamilyLedgerStorage {
    struct Revision: Hashable, Sendable {
        fileprivate let scope: FamilySpaceScope
        fileprivate let token: UUID
    }

    struct Opened: Sendable {
        let snapshot: MoneySnapshot
        let revision: Revision
        var spaceID: UUID { revision.scope.spaceID }

        fileprivate init(snapshot: MoneySnapshot, revision: Revision) {
            self.snapshot = snapshot
            self.revision = revision
        }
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
    }

    private let scope: FamilySpaceScope
    private let directory: URL
    private var currentRevision: Revision?
    private var currentSnapshot: MoneySnapshot?
    private var closed = false

    init(scope: FamilySpaceScope, root: URL = FamilySpaceScope.defaultRoot) {
        self.scope = scope
        self.directory = scope.ledgerDirectory(in: root)
    }

    /// Explicit creation only; never seed a Family space from Personal data.
    func createEmpty(currencyCode: String, now: Date, calendar: Calendar) throws -> Opened {
        try requireOpen()
        guard currentRevision == nil else { throw StorageError.alreadyExists }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        switch MoneySnapshot.load(from: directory) {
        case .empty: break
        case .loaded: throw StorageError.alreadyExists
        case .erased: throw StorageError.erased
        case .damaged: throw StorageError.recoveryRequired
        case .tooNew(let version): throw StorageError.newerSchema(version)
        }
        let snapshot = MoneySnapshot.empty(currencyCode: currencyCode, now: now, calendar: calendar)
        try validate(snapshot)
        try snapshot.save(in: directory)
        return opened(snapshot)
    }

    /// Loading must not silently create an empty replacement on I/O failure.
    func openExisting() throws -> Opened {
        try requireOpen()
        currentRevision = nil
        currentSnapshot = nil
        // Distinguish a missing directory from other errors; no fileExists
        // check that could mistake a protected file for missing data.
        do {
            _ = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            throw StorageError.notFound
        } catch CocoaError.fileNoSuchFile {
            throw StorageError.notFound
        }
        switch MoneySnapshot.load(from: directory) {
        case .loaded(let snapshot):
            try validate(snapshot)
            return opened(snapshot)
        case .empty: throw StorageError.notFound
        case .erased: throw StorageError.erased
        case .damaged: throw StorageError.recoveryRequired
        case .tooNew(let version): throw StorageError.newerSchema(version)
        }
    }

    /// A stale async edit or a revision from any other space cannot commit.
    /// Revision advances only after a successful durable local write.
    func commit(_ snapshot: MoneySnapshot, expecting revision: Revision) throws -> Opened {
        try requireOpen()
        guard revision == currentRevision, revision.scope == scope, let prior = currentSnapshot else {
            throw StorageError.staleRevision
        }
        guard Set(prior.deletedPaymentIDs).isSubset(of: Set(snapshot.deletedPaymentIDs)),
              Set(prior.deletedStatementIdentities).isSubset(of: Set(snapshot.deletedStatementIdentities)) else {
            throw StorageError.invalidSnapshot
        }
        try validate(snapshot)
        try snapshot.save(in: directory)
        return opened(snapshot)
    }

    /// Irreversibly invalidate this local handle. Session/UI teardown and
    /// cancellation of in-flight sync must happen in the coordinator too.
    func close() {
        closed = true
        currentRevision = nil
        currentSnapshot = nil
    }

    private func requireOpen() throws {
        guard !closed else { throw StorageError.closed }
    }

    private func opened(_ snapshot: MoneySnapshot) -> Opened {
        let revision = Revision(scope: scope, token: UUID())
        currentRevision = revision
        currentSnapshot = snapshot
        return Opened(snapshot: snapshot, revision: revision)
    }

    private func validate(_ snapshot: MoneySnapshot) throws {
        // No legacy remote-placeholder payments or personal widget/import
        // rollback metadata may enter this new ledger through this boundary.
        guard snapshot.version == MoneySnapshot.currentVersion,
              snapshot.widgetLedgerID == nil,
              snapshot.statementImportReceipt == nil,
              snapshot.payments.allSatisfy({ $0.addedBy == nil && $0.attachmentFilename == nil }),
              snapshot.hasConsistentStatementDeletions else {
            throw StorageError.invalidSnapshot
        }
        // The first slice deliberately excludes attachments; scope-aware
        // attachment support must land before enabling shared receipts.
        do {
            try LocalBackupService.validateSnapshotSemantics(snapshot, bundledAttachments: [])
        } catch {
            throw StorageError.invalidSnapshot
        }
    }
}
