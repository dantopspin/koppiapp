import Foundation

enum SharedSyncPhase: Equatable {
    case idle, syncing, queued

    mutating func begin() -> Bool {
        switch self {
        case .idle: self = .syncing; return true
        case .syncing, .queued: self = .queued; return false
        }
    }

    mutating func end(succeeded: Bool) -> Bool {
        let again = self == .queued && succeeded
        self = .idle
        return again
    }
}
