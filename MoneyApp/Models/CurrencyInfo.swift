import Foundation

/// Per-currency facts that must not depend on the user's locale.
enum CurrencyInfo {
    /// Legacy persisted precision contract (snapshot versions through 30).
    /// Do not change this table until ledger, backup and sync migration is atomic.
    /// Everything not listed historically uses 2; this is not a complete ISO table.
    private static let fractionDigitsByCode: [String: Int] = [
        "JPY": 0, "KRW": 0, "VND": 0, "CLP": 0, "ISK": 0, "UGX": 0, "XAF": 0, "XOF": 0, "PYG": 0,
        "KWD": 3, "BHD": 3, "OMR": 3, "JOD": 3, "TND": 3, "IQD": 3, "LYD": 3,
    ]

    /// Amounts are stored as integers of minor units with each currency's own decimals
    /// (0 JPY, 2 GBP, 3 KWD).
    static func fractionDigits(for code: String) -> Int {
        fractionDigitsByCode[code.uppercased()] ?? 2
    }

    enum PrecisionRescaleResult: Equatable, Sendable {
        case exact(Int)
        case nonRepresentable
        case overflow
        case invalidPrecision
    }

    /// Migration primitive only; the live storage precision remains unchanged.
    /// Preserve the major-unit value exactly. Never round away legacy balances,
    /// and never use abs() (Int.min is a valid signed persisted balance).
    static func rescaleMinorUnits(_ units: Int, from oldDigits: Int, to newDigits: Int) -> PrecisionRescaleResult {
        guard (0...9).contains(oldDigits), (0...9).contains(newDigits) else { return .invalidPrecision }
        guard oldDigits != newDigits else { return .exact(units) }
        var factor = 1
        for _ in 0..<abs(newDigits - oldDigits) {
            let next = factor.multipliedReportingOverflow(by: 10)
            guard !next.overflow else { return .overflow }
            factor = next.partialValue
        }
        if newDigits > oldDigits {
            let scaled = units.multipliedReportingOverflow(by: factor)
            return scaled.overflow ? .overflow : .exact(scaled.partialValue)
        }
        guard units % factor == 0 else { return .nonRepresentable }
        return .exact(units / factor)
    }

}
