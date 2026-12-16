import Foundation
import PDFKit

/// Initial, intentionally narrow text-table adapter. PDF extraction does not
/// establish reading order for arbitrary layouts; uncertain tables fail closed.
enum PDFStatementImporter {
    static let maximumPages = 100
    static let maximumTextBytes = 2 * 1024 * 1024
    private static let pageSeparator = "\u{000C}"

    enum ImportError: Error, Equatable {
        case unreadable
        case locked
        case scannedOrMissingText
        case tooLarge
        case unsupportedTable
        case ambiguousAccount
    }

    static func extractText(_ data: Data) throws -> String {
        guard data.count <= OFXImporter.maximumBytes else { throw ImportError.tooLarge }
        guard let document = PDFDocument(data: data) else { throw ImportError.unreadable }
        guard !document.isLocked else { throw ImportError.locked }
        guard document.pageCount > 0 else { throw ImportError.unreadable }
        guard document.pageCount <= maximumPages else { throw ImportError.tooLarge }
        var pages: [String] = []
        var bytes = 0
        for index in 0..<document.pageCount {
            guard let text = document.page(at: index)?.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ImportError.scannedOrMissingText
            }
            guard !text.contains(pageSeparator), !text.contains("\0") else { throw ImportError.unsupportedTable }
            bytes += text.utf8.count + pageSeparator.utf8.count
            guard bytes <= maximumTextBytes else { throw ImportError.tooLarge }
            pages.append(text)
        }
        return pages.joined(separator: pageSeparator)
    }

    /// Supports a single signed-amount table with explicit ISO currency in its
    /// header, clear column boundaries, and unambiguous calendar dates.
    /// Never infer direction from merchant text, or use a balance as an amount.
    static func parse(_ text: String) throws -> CSVImporter.Result {
        guard text.utf8.count <= maximumTextBytes else { throw ImportError.tooLarge }
        let pages = text.components(separatedBy: pageSeparator)
        guard pages.count <= maximumPages else { throw ImportError.tooLarge }
        let header = try NSRegularExpression(pattern: #"(?iu)^(?:date|transaction date|дата|операция күні)\s+(?:description|merchant|описание|сипаттама|libellé)\s+(?:amount|сумма|сома|montant)\s*\(([A-Z]{3})\)$"#)
        let separators = try NSRegularExpression(pattern: #"(?:\t+|[ \u00A0\u202F]{2,})"#)
        let iso = CSVImporter.makeFormatter("yyyy-MM-dd")
        let european = CSVImporter.makeFormatter("dd.MM.yyyy")
        var expectedCurrency: String?
        var accountMarker: String?
        var rows: [ImportedRow] = []
        for page in pages {
            let lines = page.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let headers = lines.indices.filter {
                header.firstMatch(in: lines[$0], range: NSRange(lines[$0].startIndex..., in: lines[$0])) != nil
            }
            guard headers.count == 1, let index = headers.first,
                  let match = header.firstMatch(in: lines[index], range: NSRange(lines[index].startIndex..., in: lines[index])),
                  let currencyRange = Range(match.range(at: 1), in: lines[index]) else {
                throw ImportError.unsupportedTable
            }
            let currency = String(lines[index][currencyRange]).uppercased()
            guard Locale.commonISOCurrencyCodes.contains(currency),
                  expectedCurrency == nil || expectedCurrency == currency else { throw ImportError.ambiguousAccount }
            expectedCurrency = currency
            let markers = lines[..<index].filter {
                $0.range(of: #"(?iu)^(?:account|account number|сч[её]т|шот)\s*:\s*\S"#, options: .regularExpression) != nil
            }
            guard markers.count <= 1 else { throw ImportError.ambiguousAccount }
            if pages.count > 1 {
                guard let marker = markers.first,
                      accountMarker == nil || accountMarker == marker else { throw ImportError.ambiguousAccount }
                accountMarker = marker
            }
            // A transaction-like line before the recognized table may indicate
            // that PDFKit reordered a column or a second table was present.
            guard !lines[..<index].contains(where: {
                $0.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}\s|^[0-9]{2}\.[0-9]{2}\.[0-9]{4}\s"#,
                         options: .regularExpression) != nil
            }) else { throw ImportError.unsupportedTable }
            let digits = CurrencyInfo.fractionDigits(for: currency)
            let body = Array(lines.dropFirst(index + 1))
            guard !body.isEmpty else { throw ImportError.unsupportedTable }
            let priorCount = rows.count
            for (position, line) in body.enumerated() {
                if position == body.count - 1,
                   line.range(of: #"(?iu)^page\s+[0-9]+\s+of\s+[0-9]+$"#, options: .regularExpression) != nil { continue }
                var fields: [String] = []
                var cursor = line.startIndex
                for match in separators.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    guard let range = Range(match.range, in: line) else { throw ImportError.unsupportedTable }
                    fields.append(String(line[cursor..<range.lowerBound]))
                    cursor = range.upperBound
                }
                fields.append(String(line[cursor...]))
                guard fields.count == 3, !fields[1].isEmpty,
                      let date = strictDate(fields[0], iso: iso, european: european),
                      let amount = signedAmount(fields[2], digits: digits), amount != 0 else {
                    throw ImportError.unsupportedTable
                }
                let note = fields[1]
                // A transfer cannot safely be reconstructed from one account.
                guard note.range(of: #"(?iu)\b(transfer\w*|перевод\w*|аударым\w*|virement\w*|transfert\w*)\b"#, options: .regularExpression) == nil else {
                    throw ImportError.unsupportedTable
                }
                rows.append(ImportedRow(date: date, minorUnits: abs(amount), isMoneyIn: amount > 0,
                    note: note, category: amount > 0 ? .income : SpokenPaymentParser.guessCategory(for: note.lowercased()),
                    currencyCode: currency))
            }
            guard rows.count > priorCount else { throw ImportError.unsupportedTable }
        }
        guard !rows.isEmpty else { throw ImportError.unsupportedTable }
        return CSVImporter.Result(rows: rows, skippedLines: 0)
    }

    private static func strictDate(_ value: String, iso: DateFormatter, european: DateFormatter) -> Date? {
        for formatter in [iso, european] {
            if let date = formatter.date(from: value), formatter.string(from: date) == value { return date }
        }
        return nil
    }

    private static func signedAmount(_ value: String, digits: Int) -> Int? {
        guard (0...9).contains(digits),
              value.range(of: #"^[+-][0-9]+(?:[.,][0-9]+)?$|^\([0-9]+(?:[.,][0-9]+)?\)$"#, options: .regularExpression) != nil else { return nil }
        let negative = value.hasPrefix("-") || value.hasPrefix("(")
        let unsigned = value.hasPrefix("(") ? String(value.dropFirst().dropLast()) : String(value.dropFirst())
        let parts = unsigned.replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= digits,
              !(unsigned.contains(",") && fraction.count == 3) else { return nil }
        let minor = String(whole) + fraction + String(repeating: "0", count: digits - fraction.count)
        guard let amount = Int(minor) else { return nil }
        return negative ? -amount : amount
    }
}
