import Foundation

/// Transient candidate state. Not a second ledger and not a bank connection.
/// A source assertion is independent of user review and authentication.
enum TransactionLifecycle: String, Hashable, Sendable {
    case unspecified, pending, booked, corrected, reversed, removed

    var canEnterStatementLedger: Bool {
        self == .unspecified || self == .booked
    }
}

/// Read-only policy for provider candidates. No state here mutates a payment,
/// advances a sync cursor or interprets a removal as a refund.
enum TransactionLifecyclePolicy {
    enum Decision: Equatable, Sendable {
        case eligibleForReview, holdPending, requireReconciliation, rejectMissingIdentity
    }

    static func decision(for lifecycle: TransactionLifecycle, hasScopedIdentity: Bool) -> Decision {
        switch lifecycle {
        case .unspecified, .booked: .eligibleForReview
        case .pending: .holdPending
        case .corrected, .reversed, .removed:
            hasScopedIdentity ? .requireReconciliation : .rejectMissingIdentity
        }
    }
}
