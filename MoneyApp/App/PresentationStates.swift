import Foundation

enum PaydayPromptState: Equatable {
    case idle, failed
    mutating func record(success: Bool) { self = success ? .idle : .failed }
}

enum TodayReviewState: Equatable {
    case idle, scheduled(paymentID: UUID, token: UUID), blocked

    mutating func finish(token: UUID) {
        guard case .scheduled(_, let current) = self, current == token else { return }
        self = .idle
    }
}

enum TourEligibility: Equatable {
    case blocked, eligible, presenting
    static func resolve(seen: Bool, presenting: Bool, screenClear: Bool, hasStops: Bool) -> Self {
        if presenting { return .presenting }
        return !seen && screenClear && hasStops ? .eligible : .blocked
    }
}

enum ReceiptScanState: Equatable {
    case idle, reading(UUID), ready(ReceiptReading), failed

    var isReading: Bool {
        if case .reading = self { return true }
        return false
    }

    var reading: ReceiptReading? {
        if case .ready(let result) = self { return result }
        return nil
    }

    mutating func finish(token: UUID, result: Self) {
        guard self == .reading(token), !result.isReading else { return }
        self = result
    }
}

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
