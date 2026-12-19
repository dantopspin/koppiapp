@preconcurrency import CloudKit
import Foundation

/// Pure classification only. The scheduler must recover the frozen attempt
/// before retrying; exhaustion is never permission to discard financial intent.
enum FamilyCloudRetryPolicy {
    enum Action: Equatable, Sendable {
        case retry(after: TimeInterval)
        case reconcile
        case reauthorize
        case needsAttention
    }

    static func action(code: CKError.Code, failures: Int,
                       retryAfter: TimeInterval? = nil, jitter: Double = 0.5) -> Action {
        switch code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable,
             .requestRateLimited, .zoneBusy, .serverResponseLost:
            let exponent = min(max(failures, 0), 8)
            let fraction = jitter.isFinite ? min(max(jitter, 0), 1) : 0.5
            let delay = min(300, pow(2, Double(exponent)) * (1 + fraction))
            let server = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
            return .retry(after: max(delay, server))
        case .serverRecordChanged, .batchRequestFailed, .partialFailure, .changeTokenExpired:
            return .reconcile
        case .notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone, .unknownItem:
            return .reauthorize
        default:
            return .needsAttention
        }
    }
}
