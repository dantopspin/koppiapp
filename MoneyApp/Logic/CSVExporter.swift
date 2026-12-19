import Foundation

/// Every payment as CSV that opens in Numbers, Excel and Google Sheets, and that
/// `CSVImporter` reads back. Amounts are plain decimals with a dot; money out is negative.
enum CSVExporter {
    static func csv(payments: [Payment], cards: [Card], customCategories: [CustomCategory] = []) -> String {
        // Local to this export: DateFormatter is not shared across tasks.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let cardNames = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.name) })
        // Preserve the previous first-match behavior even for duplicate metadata.
        let categoryNames = Dictionary(customCategories.map { ($0.category, $0.name) },
                                       uniquingKeysWith: { first, _ in first })
        var fallbackNames: [SpendCategory: String] = [:]
        let textColumns: Set<Int> = [4, 5, 6, 7]
        var lines = ["Date,Amount,Currency,Type,What for,Card,Description,Destination account,Destination amount,Destination currency,Koppi CSV v1"]
        for payment in payments.oldestFirst() {
            let sign = payment.kind == .moneyOut ? "-" : ""
            let categoryName: String
            if let name = categoryNames[payment.category] ?? fallbackNames[payment.category] {
                categoryName = name
            } else {
                categoryName = String(localized: payment.category.title)
                fallbackNames[payment.category] = categoryName
            }
            let fields = [
                formatter.string(from: payment.date),
                sign + plain(payment.amount),
                payment.amount.currencyCode,
                typeName(payment.kind),
                categoryName,
                cardNames[payment.cardID] ?? "",
                payment.note,
                payment.destinationCardID.flatMap { cardNames[$0] } ?? "",
                payment.destinationAmount.map { plain($0) } ?? "",
                payment.destinationAmount?.currencyCode ?? "",
            ]
            lines.append((fields.enumerated().map { index, field in
                escape(textColumns.contains(index) ? protectText(field) : field)
            } + [""]).joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }

    static func plain(_ money: Money) -> String {
        let digits = money.fractionDigits
        let magnitude = money.minorUnits.magnitude
        var scale: UInt = 1
        for _ in 0..<digits { scale *= 10 }
        guard digits > 0 else { return "\(magnitude)" }
        var fraction = "\(magnitude % scale)"
        while fraction.count < digits { fraction = "0" + fraction }
        return "\(magnitude / scale).\(fraction)"
    }

    // Escape original apostrophes too, so only our own marked exports can be reversed.
    static func protectText(_ field: String) -> String {
        let first = field.drop(while: { $0 == " " }).first
        if field.hasPrefix("\u{27}") || first.map({ "=+-@\t\r\n".contains($0) }) == true {
            return "\u{27}" + field
        }
        return field
    }

    static func unprotectText(_ field: String) -> String {
        guard field.hasPrefix("\u{27}") else { return field }
        let original = String(field.dropFirst())
        return protectText(original) == field ? original : field
    }

    static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacing("\"", with: "\"\"") + "\""
    }

    private static func typeName(_ kind: Payment.Kind) -> String {
        switch kind {
        case .moneyOut: "expense"
        case .moneyIn: "income"
        case .move: "move"
        }
    }
}
