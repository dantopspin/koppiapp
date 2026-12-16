import ActivityKit
import Foundation

/// Deliberately contains no financial information, merchant, account,
/// transaction ID or count. Both targets share this type.
struct KoppiPulseAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let expiresAt: Date
    }
}
