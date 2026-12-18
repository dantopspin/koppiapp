import Foundation

/// Amount text for the watch. Whole amounts drop the decimals ($30), others keep them ($4.50).
/// Never abbreviates: the full number always shows, and the view shrinks it to fit.
enum WatchMoney {
    /// `wholeUnits`: drop the cents, rounding toward zero so a budget is never overstated.
    static func text(minorUnits: Int, currencyCode: String, fractionDigits: Int, wholeUnits: Bool = false) -> String {
        let digits = max(0, min(9, fractionDigits))
        var scale = Decimal(1)
        var divisor = 1
        for _ in 0..<digits { scale *= 10; divisor *= 10 }
        let value = wholeUnits ? Decimal(minorUnits / divisor) : Decimal(minorUnits) / scale
        let isWhole = wholeUnits || digits == 0 || minorUnits % divisor == 0
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currencyCode
        formatter.currencySymbol = symbol(for: currencyCode)
        formatter.minimumFractionDigits = isWhole ? 0 : digits
        formatter.maximumFractionDigits = isWhole ? 0 : digits
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "\(minorUnits)"
    }

    private static var symbols: [String: String] = [:]

    /// "$" for USD, "₸" for KZT: the symbol people at home see, not "US$" or a bare code.
    private static func symbol(for code: String) -> String {
        if let known = symbols[code] { return known }
        var found: String?
        let home = Locale(identifier: "und_" + code.prefix(2))
        if home.currency?.identifier == code { found = home.currencySymbol }
        if found == nil {
            for id in Locale.availableIdentifiers {
                let locale = Locale(identifier: id)
                if locale.currency?.identifier == code, let symbol = locale.currencySymbol {
                    found = symbol
                    break
                }
            }
        }
        let result = found ?? code
        symbols[code] = result
        return result
    }

    /// The Digital Crown moves in whole units for big daily numbers and halves for small ones.
    static func crownStep(dailyMinorUnits: Int, fractionDigits: Int) -> Double {
        var scale = 1.0
        for _ in 0..<max(0, fractionDigits) { scale *= 10 }
        let daily = Double(max(dailyMinorUnits, 0)) / scale
        if daily < 100 { return fractionDigits > 0 ? 0.5 : 1 }
        let digits = Int(log10(daily).rounded(.down)) + 1
        return max(1, pow(10, Double(digits - 2)))
    }
}
