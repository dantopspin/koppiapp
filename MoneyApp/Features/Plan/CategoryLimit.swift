import Foundation

struct CategoryLimit: Identifiable, Hashable {
    let category: SpendCategory
    let limit: Int
    let spent: Int
    let currencyCode: String

    var id: SpendCategory { category }

    var fraction: Double {
        guard limit > 0 else { return 0 }
        return Double(spent) / Double(limit)
    }

    /// Match the optional notification threshold without rounding large values.
    var isNearLimit: Bool { limit > 0 && spent >= limit - limit / 5 }
}
