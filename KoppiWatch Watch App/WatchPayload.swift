import Foundation

// KEEP IDENTICAL: this file exists in both the Koppi app and the KoppiWatch Watch App
// targets (they cannot share one file without Xcode target membership). If you change one
// copy, change the other.

/// What the iPhone tells the watch. Whole numbers are minor units (cents), like everywhere in Koppi.
nonisolated struct WatchPayload: Codable, Equatable, Sendable {
    struct Preset: Codable, Equatable, Sendable, Identifiable {
        var id: UUID
        var title: String
        var amountMinorUnits: Int
        var categoryRaw: String
    }

    struct CategoryChoice: Codable, Equatable, Sendable, Identifiable {
        var raw: String
        var name: String
        var id: String { raw }
    }

    var currencyCode: String
    var fractionDigits: Int
    var dailyAmount: Int
    var remainingToday: Int
    var tomorrowAmount: Int?
    /// False until the plan is set up on the iPhone.
    var hasPlan: Bool
    /// True while amounts must stay hidden (app lock is on). Amounts are sent as 0 then.
    var isLocked: Bool
    var presets: [Preset]
    var categories: [CategoryChoice]
    /// Watch payments the iPhone has already recorded, so the watch can stop counting them itself.
    var acknowledgedIDs: [UUID]

    static let contextKey = "koppi.watch.payload"

    static func unavailable(locked: Bool) -> WatchPayload {
        WatchPayload(currencyCode: "USD", fractionDigits: 2, dailyAmount: 0, remainingToday: 0,
                     tomorrowAmount: nil, hasPlan: false, isLocked: locked,
                     presets: [], categories: [], acknowledgedIDs: [])
    }
}

/// A payment typed on the watch, on its way to the iPhone.
nonisolated struct WatchExpense: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var amountMinorUnits: Int
    var currencyCode: String
    var categoryRaw: String
    /// A favourite's name, or empty for "Other amount".
    var title: String
    var date: Date

    static let userInfoKey = "koppi.watch.expense"
}
