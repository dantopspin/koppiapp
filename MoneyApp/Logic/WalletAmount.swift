import Foundation

/// Reads the Wallet transaction amount that Shortcuts passes as text, such as
/// "$12.34", "CA$12.34" or "1 234,56 ₸". Returns nil instead of guessing.
enum WalletAmount {
    private static let symbols: [String: String] = [
        "US$": "USD", "CA$": "CAD", "A$": "AUD", "NZ$": "NZD", "S$": "SGD", "HK$": "HKD",
        "MX$": "MXN", "R$": "BRL", "CN¥": "CNY", "JP¥": "JPY", "元": "CNY", "€": "EUR",
        "£": "GBP", "₸": "KZT", "₽": "RUB", "₩": "KRW", "₫": "VND", "₹": "INR",
        "₺": "TRY", "₴": "UAH", "₾": "GEL", "฿": "THB", "₱": "PHP", "₪": "ILS", "zł": "PLN",
    ]
    private static let dollarCodes: Set<String> = [
        "USD", "CAD", "AUD", "NZD", "SGD", "HKD", "MXN", "ARS", "CLP", "COP",
    ]
    private static let yenCodes: Set<String> = ["JPY", "CNY"]

    /// - Parameters:
    ///   - explicitCurrency: the code the user set in the automation, if any.
    ///   - cardCurrency: currency of the card the payment will land on.
    ///   - regionCurrency: the iPhone region's currency, which iOS writes with a bare symbol.
    static func parse(
        _ text: String,
        explicitCurrency: String?,
        cardCurrency: String,
        regionCurrency: String?,
        locale: Locale = .current
    ) -> Money? {
        var body = text
        for space in ["\u{00A0}", "\u{202F}", "\u{2009}"] {
            body = body.replacingOccurrences(of: space, with: " ")
        }
        for mark in ["\u{200E}", "\u{200F}", "\u{061C}"] {
            body = body.replacingOccurrences(of: mark, with: "")
        }
        body = body.replacingOccurrences(of: "\u{FFE5}", with: "¥")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let isDigit: (Character) -> Bool = { $0.isASCII && $0.isNumber }
        guard body.utf8.count <= 64,
              let first = body.firstIndex(where: isDigit),
              let last = body.lastIndex(where: isDigit) else { return nil }

        // Refunds and reversals are not spending.
        let affixes = [String(body[..<first]), String(body[body.index(after: last)...])]
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !affixes.contains(where: { $0.contains("-") || $0.contains("−") || $0.contains("(") }) else {
            return nil
        }

        func code(for affix: String) -> String? {
            if let known = symbols[affix] { return known }
            if Locale.commonISOCurrencyCodes.contains(affix.uppercased()) { return affix.uppercased() }
            if affix == "$" {
                if let explicitCurrency, dollarCodes.contains(explicitCurrency) { return explicitCurrency }
                if let regionCurrency, dollarCodes.contains(regionCurrency) { return regionCurrency }
                // Outside dollar regions iOS marks other dollars (CA$, A$), so "$" is US.
                return "USD"
            }
            if affix == "¥" {
                return [explicitCurrency, regionCurrency, cardCurrency]
                    .compactMap { $0 }
                    .first { yenCodes.contains($0) }
            }
            return nil
        }

        var codes: Set<String> = []
        for affix in affixes where !affix.isEmpty {
            guard let found = code(for: affix) else { return nil }
            codes.insert(found)
        }
        guard codes.count <= 1 else { return nil }
        let currency = codes.first ?? explicitCurrency ?? cardCurrency

        return money(String(body[first...last]), currency: currency, locale: locale)
    }

    private static func isDigits(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func money(_ number: String, currency: String, locale: Locale) -> Money? {
        let digits = CurrencyInfo.fractionDigits(for: currency)
        let commas = number.filter { $0 == "," }.count
        let dots = number.filter { $0 == "." }.count

        var decimal: Character?
        if commas > 0 && dots > 0 {
            guard let comma = number.lastIndex(of: ","), let dot = number.lastIndex(of: ".") else { return nil }
            decimal = comma > dot ? "," : "."
        } else if commas + dots == 1 {
            let separator: Character = commas == 1 ? "," : "."
            let trailing = number.split(separator: separator, omittingEmptySubsequences: false).last?.count ?? 0
            // "1,234" is a thousands group unless the currency has three decimals.
            if trailing != 3 || (digits == 3 && locale.decimalSeparator == String(separator)) {
                decimal = separator
            }
        }

        var whole = Substring(number)
        var fraction = ""
        if let decimal {
            let pieces = number.split(separator: decimal, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            whole = pieces[0]
            fraction = String(pieces[1])
            guard isDigits(fraction) else { return nil }
            if digits == 0 {
                guard fraction.allSatisfy({ $0 == "0" }) else { return nil }
                fraction = ""
            }
        }
        guard fraction.count <= digits else { return nil }

        let groups = whole.split(omittingEmptySubsequences: false) { " ,.'’".contains($0) }
        guard groups.allSatisfy({ isDigits(String($0)) }) else { return nil }
        if groups.count > 1 {
            // Indian grouping puts pairs before the last three digits.
            let middle: ClosedRange<Int> = currency == "INR" ? 2...3 : 3...3
            guard (1...3).contains(groups[0].count), groups.last?.count == 3,
                  groups.dropFirst().dropLast().allSatisfy({ middle.contains($0.count) }) else { return nil }
        }

        let wholeDigits = groups.joined()
        guard wholeDigits.count <= AmountInput.maxWholeDigits else { return nil }
        let minor = wholeDigits + fraction + String(repeating: "0", count: digits - fraction.count)
        guard let units = Int(minor), units > 0 else { return nil }
        return Money(minorUnits: units, currencyCode: currency)
    }
}
