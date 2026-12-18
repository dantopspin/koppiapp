import Foundation

/// Missing, live and explicitly deleted are distinct. A missing fetch is
/// never interpreted as permission to erase or resurrect financial data.
enum FamilyRecordState<Value: Equatable & Sendable>: Equatable, Sendable {
    case absent
    case live(Value)
    case tombstone
}

/// Three-way record resolution for explicitly known versions only. In
/// particular, timestamps and numerical averaging never decide money edits.
enum FamilyRecordMerge {
    enum Resolution<Value: Equatable & Sendable>: Equatable, Sendable {
        case resolved(FamilyRecordState<Value>)
        case conflict(local: FamilyRecordState<Value>, remote: FamilyRecordState<Value>)
    }

    static func resolve<Value: Equatable & Sendable>(
        base: FamilyRecordState<Value>,
        local: FamilyRecordState<Value>,
        remote: FamilyRecordState<Value>
    ) -> Resolution<Value> {
        // Tombstones are permanent for a record identity. A restore must
        // create a new identity through a separately reviewed ledger action.
        if case .tombstone = base {
            if local == .tombstone && remote == .tombstone {
                return .resolved(.tombstone)
            }
            return .conflict(local: local, remote: remote)
        }
        // Once a record has existed, absence is incomplete evidence, not a
        // legitimate transition. Require an explicit tombstone instead.
        if case .live = base, local == .absent || remote == .absent {
            return .conflict(local: local, remote: remote)
        }
        switch PersonalSyncMerge.resolve(base: base, local: local, remote: remote) {
        case .merged(let result):
            // The inputs were all non-optional states.
            guard let result else { return .conflict(local: local, remote: remote) }
            return .resolved(result)
        case .conflict:
            return .conflict(local: local, remote: remote)
        }
    }
}

// Persist conflict evidence without conflating absence and a tombstone.
extension FamilyRecordState: Codable where Value: Codable {}
