import Foundation

/// A deterministic, fail-closed three-way merge for one independently versioned
/// record. No wall-clock ordering: concurrent edits require a resolution.
enum PersonalSyncMerge {
    enum Resolution<Value: Equatable>: Equatable {
        case merged(Value?)
        case conflict(local: Value?, remote: Value?)
    }

    static func resolve<Value: Equatable>(base: Value?, local: Value?, remote: Value?) -> Resolution<Value> {
        if local == remote { return .merged(local) }
        if local == base { return .merged(remote) }
        if remote == base { return .merged(local) }
        return .conflict(local: local, remote: remote)
    }
}
