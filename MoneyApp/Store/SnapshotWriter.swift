import Foundation

/// One serialization boundary for queued writes, synchronous lifecycle flushes
/// and deletion. Encoding stays off the main actor for ordinary writes.
/// The lock also covers the physical write: sequence checks alone cannot stop
/// an older write that was already in flight when a direct flush began.
final class SnapshotWriter: @unchecked Sendable {
    static let shared = SnapshotWriter()
    private let lock = NSLock()
    private var lastWritten = 0
    private let saveSnapshot: @Sendable (MoneySnapshot) throws -> Void
    private let removeSnapshot: @Sendable () throws -> Void

    init(save: @escaping @Sendable (MoneySnapshot) throws -> Void = { try $0.save() },
         remove: @escaping @Sendable () throws -> Void = { try MoneySnapshot.deleteSaved() }) {
        saveSnapshot = save
        removeSnapshot = remove
    }

    func write(_ snapshot: MoneySnapshot, sequence: Int) throws {
        try lock.withLock {
            guard sequence > lastWritten else { return }
            try saveSnapshot(snapshot)
            // Only once it landed: a failed write must not make an older one that
            // is skipped because of it look saved.
            lastWritten = sequence
        }
    }

    func delete(sequence: Int) throws {
        try lock.withLock {
            // Invalidate queued writes even if deletion partly fails.
            lastWritten = max(lastWritten, sequence)
            try removeSnapshot()
        }
    }
}
