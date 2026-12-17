import Foundation

/// Formatting is presentation only. The editable representation remains ASCII
/// digits, an optional minus and a dot; never feed grouped text to the ledger.
enum LiveAmountFormat {
    private static let posix = Locale(identifier: "en_US_POSIX")

    static func canonical(_ displayed: String, locale: Locale, fractionDigits: Int,
                          allowsNegative: Bool = false) -> String? {
        let decimal = locale.decimalSeparator ?? "."
        let grouping = locale.groupingSeparator ?? ","
        // Normalize digits and whitespace, but never discard unknown punctuation.
        // A pasted separator must either form valid locale grouping or be an
        // unambiguous alternate decimal. "12,50" must never become 1250.
        let group = grouping.allSatisfy(\.isWhitespace) ? " " : grouping
        var normalized = ""
        for char in displayed {
            if let digit = char.wholeNumberValue, (0...9).contains(digit) {
                normalized += String(digit)
            } else if char.isWhitespace, group == " " {
                normalized += " "
            } else if char == "−" { normalized += "-" }
            else { normalized.append(char) }
        }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        let negative = normalized.hasPrefix("-")
        guard !negative || allowsNegative else { return nil }
        let magnitude = negative ? String(normalized.dropFirst()) : normalized
        let decimalParts = magnitude.components(separatedBy: decimal)
        guard decimalParts.count <= 2 else { return nil }
        var whole = decimalParts[0]
        var fraction: String? = decimalParts.count == 2 ? decimalParts[1] : nil
        let alternate = decimal == "." ? "," : "."
        if !group.isEmpty, whole.contains(group) {
            if validGrouping(whole, separator: group, locale: locale) {
                whole = whole.replacingOccurrences(of: group, with: "")
            } else if group == alternate, fraction == nil {
                let parts = whole.components(separatedBy: alternate)
                guard parts.count == 2 else { return nil }
                whole = parts[0]
                fraction = parts[1]
            } else { return nil }
        } else if fraction == nil, whole.contains(alternate) {
            let parts = whole.components(separatedBy: alternate)
            guard parts.count == 2 else { return nil }
            whole = parts[0]
            fraction = parts[1]
        }
        guard whole.allSatisfy({ $0.isASCII && $0.isNumber }),
              fraction?.allSatisfy({ $0.isASCII && $0.isNumber }) ?? true else { return nil }
        var raw = (negative ? "-" : "") + whole + (fraction.map { "." + $0 } ?? "")
        guard raw.count <= 30, raw.filter({ $0 == "." }).count <= 1 else { return nil }
        if raw.hasPrefix(".") { raw = "0" + raw }
        if raw.hasPrefix("-.") { raw = "-0" + String(raw.dropFirst()) }
        if let dot = raw.firstIndex(of: ".") {
            guard fractionDigits > 0, raw.distance(from: raw.index(after: dot), to: raw.endIndex) <= fractionDigits else { return nil }
        }
        // Remove redundant leading zeroes without losing an unfinished fraction.
        let rawNegative = raw.hasPrefix("-")
        let rawMagnitude = rawNegative ? String(raw.dropFirst()) : raw
        let parts = rawMagnitude.split(separator: ".", omittingEmptySubsequences: false)
        if let whole = parts.first, !whole.isEmpty {
            let trimmed = whole.drop(while: { $0 == "0" })
            let normalized = trimmed.isEmpty ? "0" : String(trimmed)
            raw = (rawNegative ? "-" : "") + normalized + (parts.count == 2 ? "." + String(parts[1]) : "")
        }
        return raw
    }

    private static func validGrouping(_ value: String, separator: String, locale: Locale) -> Bool {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        let primary = max(1, formatter.groupingSize)
        let secondary = formatter.secondaryGroupingSize > 0 ? formatter.secondaryGroupingSize : primary
        let groups = value.components(separatedBy: separator)
        guard groups.count > 1, let first = groups.first, let last = groups.last,
              (1...secondary).contains(first.count), last.count == primary,
              groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return false }
        return groups.dropFirst().dropLast().allSatisfy { $0.count == secondary }
    }

    /// Remove only separators that we inserted in the previous presentation.
    /// An explicitly typed comma/dot is a decimal key, even with a different
    /// keyboard locale. A multi-character paste is parsed strictly as written.
    static func editingCanonical(_ proposed: String, previous: String, locale: Locale,
                                 fractionDigits: Int, allowsNegative: Bool = false) -> String? {
        let old = Array(previous), new = Array(proposed)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let inserted = String(new[prefix..<(new.count - suffix)])
        let decimal = locale.decimalSeparator ?? "."
        let grouping = locale.groupingSeparator ?? ","
        func stripOld(_ part: String) -> String {
            guard !grouping.isEmpty else { return part }
            return part.replacingOccurrences(of: grouping, with: "")
        }
        let left = stripOld(String(new.prefix(prefix)))
        let right = stripOld(String(new.suffix(suffix)))
        let middle = inserted == "." || inserted == "," ? decimal : inserted
        return canonical(left + middle + right, locale: locale,
                         fractionDigits: fractionDigits, allowsNegative: allowsNegative)
    }

    /// What a text box should show after a keystroke: the same figure, grouped.
    /// A key that would not make a number leaves the box as it was.
    static func regrouped(_ proposed: String, previous: String, locale: Locale,
                          fractionDigits: Int, allowsNegative: Bool = false) -> String {
        // Already well formed, including text we set ourselves.
        if let raw = canonical(proposed, locale: locale, fractionDigits: fractionDigits,
                               allowsNegative: allowsNegative),
           display(raw, locale: locale) == proposed { return proposed }
        guard let raw = editingCanonical(proposed, previous: previous, locale: locale,
                                         fractionDigits: fractionDigits, allowsNegative: allowsNegative)
        else { return previous }
        return display(raw, locale: locale)
    }

    static func decimal(_ raw: String) -> Decimal? {
        guard !raw.isEmpty, raw != "-" else { return nil }
        let complete = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        return Decimal(string: complete, locale: posix)
    }

    static func exactValue(_ raw: String, currencyCode: String) -> Decimal? {
        guard let value = decimal(raw),
              let money = Money.checked(major: value, currencyCode: currencyCode),
              money.decimalValue == value else { return nil }
        return value
    }

    static func display(_ raw: String, locale: Locale) -> String {
        guard !raw.isEmpty else { return "" }
        let negative = raw.hasPrefix("-")
        let magnitude = negative ? String(raw.dropFirst()) : raw
        let parts = magnitude.split(separator: ".", omittingEmptySubsequences: false)
        let whole = parts.first.map { String($0) } ?? ""
        let wholeText: String
        if let number = Decimal(string: whole, locale: posix), !whole.isEmpty {
            wholeText = number.formatted(.number.locale(locale).grouping(.automatic).precision(.fractionLength(0)))
        } else { wholeText = whole }
        let digits = (0...9).map { $0.formatted(.number.locale(locale).grouping(.never)) }
        let fraction = parts.count == 2 ? (locale.decimalSeparator ?? ".") + parts[1].map {
            if let digit = $0.wholeNumberValue, (0...9).contains(digit) { return digits[digit] }
            return String($0)
        }.joined() : ""
        return (negative ? "-" : "") + wholeText + fraction
    }

    /// Map a caret by meaningful characters, not by the positions of inserted
    /// grouping separators. Used when editing in the middle of an amount.
    static func caret(in text: String, meaningfulCount: Int, locale: Locale) -> String.Index {
        guard meaningfulCount > 0 else { return text.startIndex }
        var count = 0
        for index in text.indices {
            if meaningful(text[index], locale: locale) { count += 1 }
            if count == meaningfulCount { return text.index(after: index) }
        }
        return text.endIndex
    }

    static func meaningful(_ char: Character, locale: Locale) -> Bool {
        char.wholeNumberValue != nil || String(char) == (locale.decimalSeparator ?? ".") || char == "-" || char == "−"
    }
}
