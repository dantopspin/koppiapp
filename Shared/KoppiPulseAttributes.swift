import ActivityKit
import Foundation

/// Deliberately contains no amounts, merchant, account or transaction ID,
/// only how many payments wait in the Check list. Both targets share this type.
struct KoppiPulseAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let expiresAt: Date
        let pendingCount: Int
    }
}
