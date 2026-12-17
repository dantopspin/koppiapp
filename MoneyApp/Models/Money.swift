import Foundation

/// An amount in one currency, stored as an integer of minor units.
/// Never use Double for money.
struct Money: Hashable, Codable, Sendable {
    var minorUnits: Int
    var currencyCode: String

    init(minorUnits: Int, currencyCode: String) {
        self.minorUnits = minorUnits
        self.currencyCode = currencyCode
    }

    /// Builds an amount from a major-unit decimal such as 12.50, rounding half up.
    init(major: Decimal, currencyCode: String) {
        let digits = CurrencyInfo.fractionDigits(for: currencyCode)
        var scaled = major * Money.scale(digits)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        self.init(minorUnits: NSDecimalNumber(decimal: rounded).intValue, currencyCode: currencyCode)
    }

    /// Strict input boundary for user-entered and converted values. Reject
    /// out-of-range amounts instead of accepting NSNumber's lossy conversion.
    static func checked(major: Decimal, currencyCode: String) -> Money? {
        guard !major.isNaN else { return nil }
        var scaled = major * scale(CurrencyInfo.fractionDigits(for: currencyCode))
        guard !scaled.isNaN else { return nil }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        guard !rounded.isNaN, rounded >= Decimal(Int.min), rounded <= Decimal(Int.max) else { return nil }
        return Money(minorUnits: NSDecimalNumber(decimal: rounded).intValue, currencyCode: currencyCode)
    }

    static func zero(_ currencyCode: String) -> Money {
        Money(minorUnits: 0, currencyCode: currencyCode)
    }

    var fractionDigits: Int {
        CurrencyInfo.fractionDigits(for: currencyCode)
    }

    var decimalValue: Decimal {
        Decimal(minorUnits) / Money.scale(fractionDigits)
    }

    var isNegative: Bool { minorUnits < 0 }

    var magnitude: Money {
        Money(minorUnits: minorUnits == Int.min ? Int.max : abs(minorUnits), currencyCode: currencyCode)
    }

    /// Region-aware formatting: $12,926.01, £12,926.01, 12.926,01 €, ₹12,34,567.00.
    /// `narrow` drops the country from the symbol ("$", not "US$"), for amounts
    /// in the reader's own currency.
    func formatted(locale: Locale = .current, showsFraction: Bool = true, narrow: Bool = false) -> String {
        var style = Decimal.FormatStyle.Currency(code: currencyCode, locale: locale)
            .precision(.fractionLength(showsFraction ? fractionDigits : 0))
        if narrow { style = style.presentation(.narrow) }
        return Money.fixGlyphs(decimalValue.formatted(style))
    }

    /// Foundation supplies semantic number fields, including locale-specific
    /// separators, currency affixes, signs, grouping and non-Latin digits.
    struct BalancePart: Equatable, Sendable {
        let text: String
        let subordinate: Bool
    }

    func balanceParts(locale: Locale = .current, showsFraction: Bool = true) -> [BalancePart] {
        let style = Decimal.FormatStyle.Currency(code: currencyCode, locale: locale)
            .precision(.fractionLength(showsFraction ? fractionDigits : 0))
        let attributed = decimalValue.formatted(style.attributed)
        let parts = attributed.runs.map { run in
            BalancePart(
                text: Self.fixGlyphs(String(attributed[run.range].characters)),
                subordinate: run.numberPart == .fraction
                    || run.numberSymbol == .decimalSeparator
                    || run.numberSymbol == .currency
            )
        }
        // If an OS formatter ever diverges, retain the canonical visible amount.
        guard parts.map(\.text).joined() == formatted(locale: locale, showsFraction: showsFraction) else {
            return [BalancePart(text: formatted(locale: locale, showsFraction: showsFraction), subordinate: false)]
        }
        return parts
    }

    /// Shortened, never cut off: £250K.
    func compactFormatted(locale: Locale = .current) -> String {
        let style = Decimal.FormatStyle.Currency(code: currencyCode, locale: locale)
            .notation(.compactName)
        return Money.fixGlyphs(decimalValue.formatted(style))
    }

    static func scale(_ digits: Int) -> Decimal {
        pow(Decimal(10), digits)
    }

    /// Medeo Sans has no fullwidth yen (￥, used by ja-JP), so swap in ¥.
    private static func fixGlyphs(_ text: String) -> String {
        text.replacing("\u{FFE5}", with: "\u{00A5}")
    }
}

extension Money: Comparable {
    static func < (lhs: Money, rhs: Money) -> Bool {
        precondition(lhs.currencyCode == rhs.currencyCode, "Compare amounts in the same currency")
        return lhs.minorUnits < rhs.minorUnits
    }
}

extension Money {
    static func + (lhs: Money, rhs: Money) -> Money {
        precondition(lhs.currencyCode == rhs.currencyCode, "Add amounts in the same currency")
        return Money(minorUnits: lhs.minorUnits.addingClamped(rhs.minorUnits), currencyCode: lhs.currencyCode)
    }

    static func - (lhs: Money, rhs: Money) -> Money {
        precondition(lhs.currencyCode == rhs.currencyCode, "Subtract amounts in the same currency")
        return Money(minorUnits: lhs.minorUnits.subtractingClamped(rhs.minorUnits), currencyCode: lhs.currencyCode)
    }
}
