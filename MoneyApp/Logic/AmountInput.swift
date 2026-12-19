import Foundation

/// Keypad entry for an amount, with a built-in calculator (+ − × ÷).
/// Kept as typed text so "12." and "12.50" survive until saving.
/// Money is converted to minor units without floating point.
struct AmountInput: Equatable, Sendable {
    enum Operator: Hashable, Sendable {
        case add, subtract, multiply, divide

        var symbol: String {
            switch self {
            case .add: "+"
            case .subtract: "−"
            case .multiply: "×"
            case .divide: "÷"
            }
        }
    }

    enum Key: Hashable, Sendable {
        case digit(Int)
        case decimal
        case delete
        case operation(Operator)
        case equals
    }

    /// The operand being typed now.
    private(set) var text: String
    /// The left-hand side, in minor units, once an operator was pressed.
    private(set) var accumulated: Int?
    private(set) var pendingOperator: Operator?
    let fractionDigits: Int
    /// Guard against absurd input (and layout bombs). 12 whole digits is plenty.
    static let maxWholeDigits = 12

    init(fractionDigits: Int, text: String = "") {
        self.fractionDigits = min(max(fractionDigits, 0), 9)
        self.text = text
    }

    init(money: Money) {
        self.fractionDigits = min(max(money.fractionDigits, 0), 9)
        let magnitude = money.minorUnits == Int.min ? Int.max : abs(money.minorUnits)
        self.text = magnitude == 0 ? "" : AmountInput.plainText(minor: magnitude, fractionDigits: self.fractionDigits)
    }

    var isEmpty: Bool { minorUnits == 0 }

    /// True while a sum like "12 + 4" is being typed.
    var isCalculating: Bool { pendingOperator != nil }

    enum ExpressionIssue: Equatable, Sendable {
        case missingOperand, divisionByZero
    }

    var expressionIssue: ExpressionIssue? {
        guard let pendingOperator else { return nil }
        if text.isEmpty { return .missingOperand }
        if pendingOperator == .divide && operandNumber == 0 { return .divisionByZero }
        return nil
    }

    var hasInvalidExpression: Bool { expressionIssue != nil }

    var canCommit: Bool { !hasInvalidExpression && minorUnits > 0 }

    /// Returns `false` when the key was ignored (so the caller can play an error haptic).
    @discardableResult
    mutating func press(_ key: Key) -> Bool {
        switch key {
        case .delete:
            if !text.isEmpty {
                text.removeLast()
                return true
            }
            guard pendingOperator != nil, let accumulated else { return false }
            pendingOperator = nil
            text = accumulated == 0 ? "" : AmountInput.plainText(minor: accumulated, fractionDigits: fractionDigits)
            self.accumulated = nil
            return true

        case .decimal:
            guard allowsDecimalInOperand, !text.contains(".") else { return false }
            text = text.isEmpty ? "0." : text + "."
            return true

        case .digit(let digit):
            guard (0...9).contains(digit) else { return false }
            if let dot = text.firstIndex(of: ".") {
                guard text[text.index(after: dot)...].count < maxOperandFractionDigits else { return false }
            } else {
                guard text.count < AmountInput.maxWholeDigits else { return false }
                if text == "0" {
                    text = "\(digit)"
                    return true
                }
            }
            text += "\(digit)"
            return true

        case .equals:
            guard pendingOperator != nil, !hasInvalidExpression else { return false }
            let result = minorUnits
            text = Self.plainText(minor: result, fractionDigits: fractionDigits)
            accumulated = nil
            pendingOperator = nil
            return true

        case .operation(let op):
            if text.isEmpty {
                // Change the operator, or start from the current total.
                if pendingOperator != nil {
                    pendingOperator = op
                    return true
                }
                return false
            }
            guard !hasInvalidExpression else { return false }
            accumulated = minorUnits
            text = ""
            pendingOperator = op
            return true
        }
    }

    /// The result in minor units, e.g. "12.5" with 2 digits → 1250, "12 + 4.5" → 1650.
    /// Never negative: an amount is a size, its direction is the payment kind.
    var minorUnits: Int {
        guard let pendingOperator, let accumulated else {
            return operandMinorUnits
        }
        guard !text.isEmpty else { return accumulated }
        let result: Int
        switch pendingOperator {
        case .add:
            let (sum, overflow) = accumulated.addingReportingOverflow(operandMinorUnits)
            result = overflow ? maxMinorUnits : sum
        case .subtract:
            result = accumulated - operandMinorUnits
        case .multiply:
            result = clamped(Decimal(accumulated) * operandNumber)
        case .divide:
            let divisor = operandNumber
            result = divisor == 0 ? accumulated : clamped(Decimal(accumulated) / divisor)
        }
        return min(max(0, result), maxMinorUnits)
    }

    /// The largest amount the keypad can make: 12 whole digits. Sums are capped
    /// here, so 999,999,999,999 × 999,999,999,999 can't overflow and crash.
    var maxMinorUnits: Int {
        let (bound, overflow) = AmountInput.scale(AmountInput.maxWholeDigits).multipliedReportingOverflow(by: AmountInput.scale(fractionDigits))
        return overflow ? Int.max : bound - 1
    }

    /// × and ÷ results, rounded, within 0...maxMinorUnits before they become an Int.
    private func clamped(_ value: Decimal) -> Int {
        if value.isNaN || value <= 0 { return 0 }
        if value >= Decimal(maxMinorUnits) { return maxMinorUnits }
        return AmountInput.round(value)
    }

    /// Localize the presentation of the typed operand without parsing it back
    /// or dropping trailing zeroes/the unfinished decimal separator.
    func localizedOperand(locale: Locale) -> String {
        LiveAmountFormat.display(text, locale: locale)
    }

    /// The left side and operator for display, e.g. (1200, .add). `nil` when not calculating.
    var pendingExpression: (lhs: Int, op: Operator)? {
        guard let pendingOperator, let accumulated else { return nil }
        return (accumulated, pendingOperator)
    }

    // MARK: Helpers

    /// × and ÷ take a plain number (4.50 × 3), so allow more decimals there.
    private var maxOperandFractionDigits: Int {
        switch pendingOperator {
        case .multiply, .divide: 3
        default: fractionDigits
        }
    }

    private var allowsDecimalInOperand: Bool {
        switch pendingOperator {
        case .multiply, .divide: true
        default: fractionDigits > 0
        }
    }

    /// The operand as money, in minor units.
    private var operandMinorUnits: Int {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !text.isEmpty, parts.count <= 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return 0 }
        let wholeText = parts[0]
        let significant = wholeText.drop(while: { $0 == "0" })
        if significant.count > Self.maxWholeDigits { return maxMinorUnits }
        let whole = Int(significant) ?? 0
        var fraction = parts.count == 2 ? String(parts[1].prefix(fractionDigits)) : ""
        while fraction.count < fractionDigits { fraction += "0" }
        let (scaled, scaleOverflow) = whole.multipliedReportingOverflow(by: Self.scale(fractionDigits))
        guard !scaleOverflow else { return maxMinorUnits }
        let (minor, additionOverflow) = scaled.addingReportingOverflow(Int(fraction) ?? 0)
        return additionOverflow ? maxMinorUnits : min(minor, maxMinorUnits)
    }

    /// The operand as a plain number, for × and ÷.
    private var operandNumber: Decimal {
        Decimal(string: text.hasSuffix(".") ? String(text.dropLast()) : text, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    private static func scale(_ digits: Int) -> Int {
        var scale = 1
        for _ in 0..<digits { scale *= 10 }
        return scale
    }

    private static func round(_ value: Decimal) -> Int {
        var input = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &input, 0, .plain)
        return NSDecimalNumber(decimal: rounded).intValue
    }

    /// 1250 with 2 digits → "12.5"; 1200 → "12".
    static func plainText(minor: Int, fractionDigits: Int) -> String {
        let factor = AmountInput.scale(fractionDigits)
        let whole = minor / factor
        guard fractionDigits > 0, minor % factor != 0 else { return "\(whole)" }
        var fraction = String(minor % factor)
        while fraction.count < fractionDigits { fraction = "0" + fraction }
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return "\(whole).\(fraction)"
    }
}

enum AmountDisplay {
    static func resultText(_ input: AmountInput, currencyCode: String, locale: Locale = .current) -> String {
        Money(minorUnits: input.minorUnits, currencyCode: currencyCode).formatted(locale: locale)
    }
}
