import Foundation

/// The text for a typed amount. The Add screen draws it.
enum AmountDisplay {
    /// Shows the fraction only once it matters, so "12" reads as £12 and "12.5" as £12.50.
    static func resultText(_ input: AmountInput, currencyCode: String, locale: Locale) -> String {
        let money = Money(minorUnits: input.minorUnits, currencyCode: currencyCode)
        var scale = 1
        for _ in 0..<money.fractionDigits { scale *= 10 }
        let showsFraction = input.text.contains(".") || input.isCalculating || input.minorUnits % scale != 0
        return money.formatted(locale: locale, showsFraction: showsFraction && money.fractionDigits > 0)
    }

    /// "£12 + 4.50" while a sum is being typed, nil otherwise.
    static func expressionText(_ input: AmountInput, currencyCode: String, locale: Locale) -> String? {
        guard let expression = input.pendingExpression else { return nil }
        let lhs = Money(minorUnits: expression.lhs, currencyCode: currencyCode).formatted(locale: locale)
        let operand = input.text.isEmpty ? "" : " \(input.localizedOperand(locale: locale))"
        return "\(lhs) \(expression.op.symbol)\(operand)"
    }
}
