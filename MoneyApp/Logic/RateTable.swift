import Foundation

/// Exchange rates against one base currency: 1 `base` = `rates[code]` of `code`.
struct RateTable: Codable, Equatable, Sendable {
    var base: String
    var rates: [String: Decimal]
    /// When the provider last updated these rates.
    var updatedAt: Date

    /// Units of `to` per 1 unit of `from`, or `nil` when either is unknown.
    func rate(from: String, to: String) -> Decimal? {
        if from == to { return 1 }
        let fromRate = from == base ? 1 : rates[from]
        let toRate = to == base ? 1 : rates[to]
        // A provider that returns 0 for a currency would otherwise convert every
        // amount to nothing and mark it converted, so the payment would count as
        // zero spending and never show as waiting for rates.
        guard let fromRate, let toRate, fromRate > 0, toRate > 0 else { return nil }
        let result = toRate / fromRate
        return result.isNaN || result <= 0 ? nil : result
    }

    /// Converts and rounds half up to the target currency's own minor units.
    func convert(_ money: Money, to code: String) -> Money? {
        guard let rate = rate(from: money.currencyCode, to: code) else { return nil }
        return Money.checked(major: money.decimalValue * rate, currencyCode: code)
    }

    /// Reject malformed and future-dated tables, but keep old valid rates available offline.
    func isValid(at instant: Date) -> Bool {
        guard base.count == 3, !rates.isEmpty,
              updatedAt.timeIntervalSince1970.isFinite,
              updatedAt.timeIntervalSince1970 > 0,
              updatedAt.timeIntervalSince(instant) <= 300 else { return false }
        return rates.allSatisfy { code, rate in
            code.count == 3 && !rate.isNaN && rate > 0
        } && (rates[base].map { $0 == 1 } ?? true)
    }

    func isStale(at instant: Date) -> Bool {
        instant.timeIntervalSince(updatedAt) >= Self.maxAge
    }

    /// Rates older than this are refreshed when the app opens.
    static let maxAge: TimeInterval = 12 * 60 * 60
}
