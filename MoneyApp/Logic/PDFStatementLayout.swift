import Foundation
import PDFKit

/// Conservative spatial adapter for digital PDFs. Only complete, explicitly
/// identified tables are converted to the existing signed-amount import format.
enum PDFStatementLayout {
    struct Token {
        let text: String
        let bounds: CGRect
    }

    private enum Column: Hashable {
        case date, description, amount, debit, credit, balance
    }

    private struct Heading {
        let columns: [Column]
        let boundaries: [CGFloat]
        let currency: String?
    }

    private struct Entry {
        let date: String
        var note: String
        let amount: Int
        let balance: Int?
    }

    private static let invalid = PDFStatementImporter.ImportError.unsupportedTable
    private static let ambiguous = PDFStatementImporter.ImportError.ambiguousAccount
    private static let maximumTokens = 30_000

    /// Keep the previously accepted text-table format. Never retry a known
    /// account/currency conflict through another parser.
    static func extractStatementText(_ data: Data) throws -> String {
        let plain = try PDFStatementImporter.extractText(data)
        do {
            _ = try PDFStatementImporter.parse(plain)
            return plain
        } catch PDFStatementImporter.ImportError.unsupportedTable {
            // Only the unsupported layout error is eligible for spatial reconstruction.
        }
        guard let document = PDFDocument(data: data), !document.isLocked else { throw invalid }
        let word = try NSRegularExpression(pattern: #"\S+"#)
        var pages: [[Token]] = []
        var tokenCount = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), page.rotation == 0,
                  let text = page.string else { throw invalid }
            let source = text as NSString
            let matches = word.matches(in: text, range: NSRange(location: 0, length: source.length))
            guard matches.count <= maximumTokens - tokenCount else {
                throw PDFStatementImporter.ImportError.tooLarge
            }
            tokenCount += matches.count
            var tokens: [Token] = []
            for match in matches {
                let value = source.substring(with: match.range)
                guard let selection = page.selection(for: match.range),
                      selection.string == value else { throw invalid }
                let bounds = selection.bounds(for: page)
                guard validBounds(bounds) else { throw invalid }
                tokens.append(Token(text: value, bounds: bounds))
            }
            pages.append(tokens)
        }
        let canonical = try reconstruct(pages)
        // The original parser is still the final gate (including transfer rules).
        _ = try PDFStatementImporter.parse(canonical)
        return canonical
    }

    private static func validBounds(_ r: CGRect) -> Bool {
        r.minX.isFinite && r.maxX.isFinite && r.minY.isFinite && r.maxY.isFinite &&
        r.width > 0 && r.height > 0
    }

    /// Pure geometry seam for tests; PDFKit reading order is not used here.
    static func reconstruct(_ pages: [[Token]], requireVerifiedBalances: Bool = false) throws -> String {
        guard !pages.isEmpty, pages.count <= PDFStatementImporter.maximumPages else { throw invalid }
        let dateOutput = CSVImporter.makeFormatter("yyyy-MM-dd")
        let formats = ["yyyy-MM-dd", "dd.MM.yyyy", "dd MMM yyyy", "d MMM yyyy", "MMM d, yyyy"]
            .map(CSVImporter.makeFormatter)
        var expectedCurrency: String?
        var expectedAccount: String?
        var expectedColumns: Set<Column>?
        var entries: [Entry] = []
        var tokenCount = 0
        for page in pages {
            guard page.count <= maximumTokens - tokenCount else {
                throw PDFStatementImporter.ImportError.tooLarge
            }
            tokenCount += page.count
            let lines = try visualLines(page)
            let headers = lines.indices.compactMap { index in
                heading(lines[index]).map { (index, $0) }
            }
            guard headers.count == 1, let (index, header) = headers.first else { throw invalid }
            let before = lines[..<index].map { $0.map(\.text).joined(separator: " ") }
            // Do not discard a date-led row above a header.
            guard !before.contains(where: {
                matches($0, #"(?i)^(?:\d{4}-\d{2}-\d{2}|\d{1,2}[./-]\d{1,2}[./-]\d{2,4}|\d{1,2}\s+[a-z]{3}\s+\d{4}|[a-z]{3}\s+\d{1,2},?\s+\d{4})(?:\s|$)"#)
            }) else { throw invalid }
            let accounts = before.filter {
                matches($0, #"(?iu)^(?:account|account number|сч[её]т|шот)\s*:\s*\S"#)
            }
            guard accounts.count <= 1 else { throw ambiguous }
            if pages.count > 1 {
                guard let account = accounts.first,
                      expectedAccount == nil || expectedAccount == account else { throw ambiguous }
                expectedAccount = account
            }
            let currencyLines = before.filter {
                matches($0, #"(?iu)^(?:currency|валюта)\s*:"#)
            }
            guard currencyLines.count <= 1 else { throw ambiguous }
            var codes = [String]()
            if let code = header.currency { codes.append(code) }
            if let line = currencyLines.first {
                let components = line.components(separatedBy: ":")
                guard components.count == 2 else { throw ambiguous }
                let code = components[1].trimmingCharacters(in: .whitespaces).uppercased()
                codes.append(code)
            }
            guard let currency = codes.first, Locale.commonISOCurrencyCodes.contains(currency),
                  codes.allSatisfy({ $0 == currency }),
                  expectedCurrency == nil || expectedCurrency == currency else { throw ambiguous }
            expectedCurrency = currency
            let columns = Set(header.columns)
            guard expectedColumns == nil || expectedColumns == columns else { throw invalid }
            expectedColumns = columns
            let digits = CurrencyInfo.fractionDigits(for: currency)
            let firstEntry = entries.count
            var continuationAllowed = false
            for rowIndex in lines.indices where rowIndex > index {
                let line = lines[rowIndex]
                let text = line.map(\.text).joined(separator: " ")
                if rowIndex == lines.count - 1, matches(text, #"(?i)^page \d+ of \d+$"#) {
                    continue
                }
                let fields = try fieldsForLine(line, heading: header)
                let rawDate = fields[.date, default: ""]
                let note = fields[.description, default: ""]
                if rawDate.isEmpty {
                    // Only a nearby description-only line may continue a
                    // transaction. Do not attach distant page footer text.
                    let previousLine = lines[rowIndex - 1]
                    guard let previousAnchor = previousLine.first, let anchor = line.first else { throw invalid }
                    let distance = previousAnchor.bounds.midY - anchor.bounds.midY
                    guard distance > 0, distance <= 2.4 * max(previousAnchor.bounds.height, anchor.bounds.height),
                          continuationAllowed, entries.count > firstEntry, !note.isEmpty,
                          fields.allSatisfy({ $0.key == .description || $0.value.isEmpty }),
                          !matches(note, #"(?iu)^(?:opening|closing|ending|starting|available|total|subtotal|balance|итого|остаток)\b"#) else {
                        throw invalid
                    }
                    entries[entries.count - 1].note += " " + note
                    continue
                }
                guard !note.isEmpty,
                      let date = formats.lazy.compactMap({ formatter -> Date? in
                          guard let date = formatter.date(from: rawDate),
                                formatter.string(from: date) == rawDate else { return nil }
                          return date
                      }).first else { throw invalid }
                let amount: Int
                if columns.contains(.amount) {
                    guard let value = money(fields[.amount, default: ""], digits: digits, signedRequired: true),
                          value != 0 else { throw invalid }
                    amount = value
                } else {
                    guard let debit = side(fields[.debit, default: ""], digits: digits),
                          let credit = side(fields[.credit, default: ""], digits: digits),
                          (debit > 0) != (credit > 0) else { throw invalid }
                    amount = debit > 0 ? -debit : credit
                }
                let balance: Int?
                if columns.contains(.balance) {
                    guard let value = money(fields[.balance, default: ""], digits: digits, signedRequired: false) else {
                        throw invalid
                    }
                    balance = value
                } else {
                    balance = nil
                }
                entries.append(Entry(date: dateOutput.string(from: date), note: note, amount: amount, balance: balance))
                continuationAllowed = true
            }
            guard entries.count > firstEntry else { throw invalid }
        }
        guard let currency = expectedCurrency, !entries.isEmpty else { throw invalid }
        if requireVerifiedBalances {
            guard expectedColumns?.contains(.balance) == true, entries.count >= 2 else { throw invalid }
        }
        if expectedColumns?.contains(.balance) == true, entries.count > 1 {
            // A single running balance cannot independently verify a transaction.
            // For longer tables, require a consistent chronological direction.
            guard balancesAgree(entries) || balancesAgree(Array(entries.reversed())) else { throw invalid }
        }
        let digits = CurrencyInfo.fractionDigits(for: currency)
        var output = ["Date\tDescription\tAmount (\(currency))"]
        if let account = expectedAccount { output.insert(account, at: 0) }
        for entry in entries {
            output.append("\(entry.date)\t\(entry.note)\t\(canonicalAmount(entry.amount, digits: digits))")
        }
        let canonical = output.joined(separator: "\n")
        guard canonical.utf8.count <= PDFStatementImporter.maximumTextBytes else {
            throw PDFStatementImporter.ImportError.tooLarge
        }
        return canonical
    }

    private static func visualLines(_ tokens: [Token]) throws -> [[Token]] {
        guard !tokens.isEmpty, tokens.allSatisfy({
            validBounds($0.bounds) && !$0.text.isEmpty &&
            !$0.text.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" })
        }) else { throw invalid }
        let sorted = tokens.sorted {
            if $0.bounds.midY == $1.bounds.midY { return $0.bounds.minX < $1.bounds.minX }
            return $0.bounds.midY > $1.bounds.midY
        }
        var lines: [[Token]] = []
        for token in sorted {
            if let anchor = lines.last?.first,
               abs(anchor.bounds.midY - token.bounds.midY) <= min(3, min(anchor.bounds.height, token.bounds.height) * 0.3) {
                lines[lines.count - 1].append(token)
            } else {
                lines.append([token])
            }
        }
        return try lines.map { line in
            let ordered = line.sorted { $0.bounds.minX < $1.bounds.minX }
            for (left, right) in zip(ordered, ordered.dropFirst()) {
                guard left.bounds.maxX <= right.bounds.minX + 0.5 else { throw invalid }
            }
            return ordered
        }
    }

    private static func heading(_ line: [Token]) -> Heading? {
        var groups: [[Token]] = []
        for token in line {
            if let prior = groups.last?.last, token.bounds.minX - prior.bounds.maxX <= 9 {
                groups[groups.count - 1].append(token)
            } else {
                groups.append([token])
            }
        }
        var columns: [Column] = []
        var codes: [String] = []
        for group in groups {
            var label = group.map(\.text).joined(separator: " ")
            if let suffix = label.range(of: #"\s*\([A-Za-z]{3}\)$"#, options: .regularExpression) {
                let code = label[suffix].trimmingCharacters(in: CharacterSet(charactersIn: " ()")).uppercased()
                codes.append(code)
                label.removeSubrange(suffix)
            }
            let role: Column
            switch label.lowercased() {
            case "date", "transaction date", "дата", "операция күні": role = .date
            case "description", "merchant", "details", "описание", "сипаттама", "libellé": role = .description
            case "amount", "сумма", "сома", "montant": role = .amount
            case "debit", "withdrawals", "money out", "расход", "дебет", "débit": role = .debit
            case "credit", "deposits", "money in", "приход", "кредит", "crédit": role = .credit
            case "balance", "running balance", "остаток", "баланс", "solde": role = .balance
            default: return nil
            }
            columns.append(role)
        }
        let roles = Set(columns)
        let base: Set<Column> = [.date, .description]
        guard roles.count == columns.count, base.isSubset(of: roles),
              roles.subtracting([.balance]) == base.union([.amount]) ||
              roles.subtracting([.balance]) == base.union([.debit, .credit]),
              codes.dropFirst().allSatisfy({ $0 == codes.first }) else { return nil }
        var boundaries: [CGFloat] = []
        for i in 1..<groups.count {
            guard let left = groups[i - 1].last, let right = groups[i].first else { return nil }
            // Date/description are commonly left-aligned. Reserve more room
            // for a right-aligned numeric column when following description.
            let cut = columns[i - 1] == .date
                ? right.bounds.minX - 4
                : (left.bounds.maxX + right.bounds.minX) / 2
            boundaries.append(cut)
        }
        return Heading(columns: columns, boundaries: boundaries, currency: codes.first)
    }

    private static func fieldsForLine(_ tokens: [Token], heading: Heading) throws -> [Column: String] {
        var fields: [Column: [String]] = [:]
        for token in tokens {
            let leftIndex = heading.boundaries.filter { token.bounds.minX >= $0 }.count
            let rightIndex = heading.boundaries.filter { token.bounds.maxX > $0 }.count
            guard leftIndex == rightIndex else { throw invalid }
            fields[heading.columns[leftIndex], default: []].append(token.text)
        }
        return fields.mapValues { $0.joined(separator: " ") }
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func side(_ raw: String, digits: Int) -> Int? {
        if raw.isEmpty || ["-", "—", "–"].contains(raw) { return 0 }
        guard !raw.hasPrefix("-"), !raw.hasPrefix("("),
              let value = money(raw, digits: digits, signedRequired: false), value >= 0 else { return nil }
        return value
    }

    /// Exact minor units only. A separator that could be grouping or a
    /// three-place decimal is rejected unless another separator resolves it.
    private static func money(_ raw: String, digits: Int, signedRequired: Bool) -> Int? {
        guard (0...9).contains(digits), !raw.isEmpty else { return nil }
        var value = raw.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "−", with: "-")
        let negative = value.hasPrefix("-") || value.hasPrefix("(")
        if value.hasPrefix("(") {
            guard value.hasSuffix(")") else { return nil }
            value = String(value.dropFirst().dropLast())
        } else if value.hasPrefix("-") || value.hasPrefix("+") {
            value.removeFirst()
        } else if signedRequired {
            return nil
        }
        if matches(value, #"^[0-9]{1,3}(?:,[0-9]{3})+\.[0-9]+$"#) {
            value = value.replacingOccurrences(of: ",", with: "")
        } else if matches(value, #"^[0-9]{1,3}(?:\.[0-9]{3})+,[0-9]+$"#) {
            value = value.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
        } else if matches(value, #"^[0-9]{1,3}(?: [0-9]{3})+(?:[.,][0-9]+)?$"#) {
            value = value.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ",", with: ".")
        } else {
            guard matches(value, #"^[0-9]+(?:[.,][0-9]+)?$"#) else { return nil }
            let parts = value.split(whereSeparator: { $0 == "." || $0 == "," })
            if parts.count == 2, parts[1].count == 3, parts[0].count <= 3 { return nil }
            value = value.replacingOccurrences(of: ",", with: ".")
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= digits,
              let units = Int(String(whole) + fraction + String(repeating: "0", count: digits - fraction.count)) else {
            return nil
        }
        return negative ? -units : units
    }

    private static func balancesAgree(_ entries: [Entry]) -> Bool {
        for (previous, next) in zip(entries, entries.dropFirst()) {
            guard previous.date <= next.date, let start = previous.balance, let end = next.balance else { return false }
            let (expected, overflow) = start.addingReportingOverflow(next.amount)
            guard !overflow, expected == end else { return false }
        }
        return true
    }

    private static func canonicalAmount(_ amount: Int, digits: Int) -> String {
        let sign = amount < 0 ? "-" : "+"
        let raw = String(abs(amount))
        guard digits > 0 else { return sign + raw }
        let padded = String(repeating: "0", count: max(0, digits + 1 - raw.count)) + raw
        return sign + String(padded.dropLast(digits)) + "." + String(padded.suffix(digits))
    }
}
