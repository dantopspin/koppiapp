import Foundation

/// Read-only adapters for structured bank and legacy personal finance exports.
/// The ledger, duplicate detection and commit path remain shared with CSV.
enum StructuredStatementImporter {
    enum ImportError: Error, Equatable { case invalidStatement }
    private static let invalid = ImportError.invalidStatement
    private static let maximumRows = 10_000

    static func decode(_ data: Data) throws -> String {
        guard data.count <= OFXImporter.maximumBytes, let text = OFXImporter.decode(data),
              !text.contains("\0") else { throw invalid }
        return text
    }

    private static func checkedText(_ text: String) throws -> String {
        guard !text.isEmpty, text.utf8.count <= OFXImporter.maximumBytes, !text.contains("\0") else { throw invalid }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    private static func exact(_ raw: String, digits: Int, signed: Bool = false) -> Int? {
        guard (0...9).contains(digits),
              raw.range(of: signed ? #"^[+-]?[0-9]+(?:\.[0-9]+)?$"# : #"^[0-9]+(?:\.[0-9]+)?$"#,
                        options: .regularExpression) != nil else { return nil }
        let negative = raw.hasPrefix("-")
        let unsigned = raw.hasPrefix("-") || raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
        let parts = unsigned.split(separator: ".")
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.dropFirst(digits).allSatisfy({ $0 == "0" }),
              let value = Int(String(parts[0]) + String(fraction.prefix(digits)) +
                              String(repeating: "0", count: max(0, digits - fraction.count))) else { return nil }
        return negative ? -value : value
    }

    private static func date(_ value: String, format: String = "yyyy-MM-dd") -> Date? {
        let formatter = CSVImporter.makeFormatter(format)
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }

    private static func row(_ date: Date, amount: Int, note: String, currency: String?) throws -> ImportedRow {
        guard amount != 0, amount != Int.min,
              note.range(of: #"(?iu)\b(?:internal transfer|own account transfer|внутренний перевод|ішкі аударым)\b"#,
                         options: .regularExpression) == nil else { throw invalid }
        return ImportedRow(date: date, minorUnits: abs(amount), isMoneyIn: amount > 0, note: note,
            category: amount > 0 ? .income : SpokenPaymentParser.guessCategory(for: note.lowercased()), currencyCode: currency)
    }

    private static func verify(opening: Int, closing: Int, amounts: [Int]) throws {
        var balance = opening
        for amount in amounts {
            let (sum, overflow) = balance.addingReportingOverflow(amount)
            guard !overflow else { throw invalid }
            balance = sum
        }
        guard balance == closing else { throw invalid }
    }

    /// Validate bank-local dates without converting their optional time to a
    /// device timezone. Keep the date component as an immutable source fact.
    private static func camtDay(_ node: XMLNode) throws -> String {
        guard node.children.count == 1,
              let child = node.children.first,
              ["Dt", "DtTm"].contains(child.name),
              child.value.range(of: child.name == "Dt" ? #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"# :
                #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:0[0-9]|1[0-4]):[0-5][0-9])?$"#,
                options: .regularExpression) != nil else { throw invalid }
        let day = String(child.value.prefix(10))
        guard StatementBookingEvidence.validDay(day), date(day) != nil else { throw invalid }
        return day
    }

    // MARK: ISO 20022 CAMT.053

    static func parseCAMT(_ input: String) throws -> CSVImporter.Result {
        let text = try checkedText(input)
        guard !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !text.localizedCaseInsensitiveContains("<!ENTITY") else { throw invalid }
        let parser = XMLParser(data: Data(text.utf8))
        let reader = XMLReader()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.failed, let root = reader.root, root.name == "Document",
              root.namespace.range(of: #"^urn:iso:std:iso:20022:tech:xsd:camt\.053\.001\.[0-9]{2}$"#,
                                   options: .regularExpression) != nil,
              root.children.count == 1, let message = root.one("BkToCstmrStmt"),
              let statement = message.one("Stmt"), let account = statement.one("Acct"),
              let identifier = account.one("Id"), identifier.children.count == 1,
              let currency = account.one("Ccy")?.value, Locale.commonISOCurrencyCodes.contains(currency),
              let accountID = identifier.one("IBAN")?.value ?? identifier.one("Othr")?.one("Id")?.value,
              !accountID.isEmpty else { throw invalid }
        // Paginated messages require all pages; this adapter imports one complete statement.
        for pagination in [message.one("GrpHdr")?.one("MsgPgntn"), statement.one("StmtPgntn")].compactMap({ $0 }) {
            guard pagination.one("PgNb")?.value == "1", pagination.one("LastPgInd")?.value == "true" else { throw invalid }
        }
        let digits = CurrencyInfo.fractionDigits(for: currency)
        func signedAmount(_ node: XMLNode) throws -> Int {
            guard let amount = node.one("Amt"), amount.attributes["Ccy"] == currency,
                  let value = exact(amount.value, digits: digits),
                  let direction = node.one("CdtDbtInd")?.value, ["CRDT", "DBIT"].contains(direction) else { throw invalid }
            return direction == "DBIT" ? -value : value
        }
        var opening: Int?, closing: Int?
        var openingDay: String?, closingDay: String?
        for balance in statement.children(named: "Bal") {
            guard let type = balance.one("Tp")?.one("CdOrPrtry")?.one("Cd")?.value else { continue }
            if type == "OPBD" {
                guard opening == nil else { throw invalid }
                opening = try signedAmount(balance)
                guard balance.children(named: "Dt").count <= 1 else { throw invalid }
                if let node = balance.one("Dt") {
                    let day = try camtDay(node)
                    if node.one("Dt") != nil { openingDay = day }
                }
            } else if type == "CLBD" {
                guard closing == nil else { throw invalid }
                closing = try signedAmount(balance)
                guard balance.children(named: "Dt").count <= 1 else { throw invalid }
                if let node = balance.one("Dt") {
                    let day = try camtDay(node)
                    if node.one("Dt") != nil { closingDay = day }
                }
            }
        }
        let entries = statement.children(named: "Ntry")
        guard !entries.isEmpty, entries.count <= maximumRows else { throw invalid }
        var rows: [ImportedRow] = []
        var amounts: [Int] = []
        var references = Set<String>()
        for entry in entries {
            try Task.checkCancellation()
            let status = entry.one("Sts")
            let statusCode = status?.one("Cd")?.value ?? status?.value
            guard statusCode == "BOOK", entry.children(named: "RvslInd").count <= 1,
                  entry.one("RvslInd").map({ $0.value == "false" || $0.value == "0" }) ?? true,
                  let booking = entry.one("BookgDt"),
                  entry.children(named: "ValDt").count <= 1 else { throw invalid }
            let day = try camtDay(booking)
            guard let posted = date(day) else { throw invalid }
            let valueDay = try entry.one("ValDt").map(camtDay)
            let amount = try signedAmount(entry)
            let booked = Money(minorUnits: abs(amount), currencyCode: currency)
            let details = entry.children(named: "NtryDtls")
            let transactions = details.flatMap { $0.children(named: "TxDtls") }
            // A batch may contain several payments or currency conversions.
            guard details.count <= 1, transactions.count <= 1,
                  details.allSatisfy({ $0.children(named: "Btch").isEmpty }) else { throw invalid }
            let transaction = transactions.first
            // The account entry controls settlement. Retain only explicit
            // instructed amounts and corroborating transaction amounts.
            var instructed: Money?
            var transactionAmounts: [Money] = []
            func detailAmount(_ node: XMLNode) throws -> Money {
                guard node.children.count == 1, let value = node.one("Amt"),
                      let code = value.attributes["Ccy"], Locale.commonISOCurrencyCodes.contains(code),
                      let units = exact(value.value, digits: CurrencyInfo.fractionDigits(for: code)),
                      units > 0 else { throw invalid }
                return Money(minorUnits: units, currencyCode: code)
            }
            for node in [entry, transaction].compactMap({ $0 }) {
                let amountDetails = node.children(named: "AmtDtls")
                guard amountDetails.count <= 1, node.children(named: "Chrgs").isEmpty else { throw invalid }
                if let detail = amountDetails.first {
                    guard !detail.children.isEmpty,
                          detail.children.allSatisfy({ ["InstdAmt", "TxAmt"].contains($0.name) }),
                          detail.children(named: "InstdAmt").count <= 1,
                          detail.children(named: "TxAmt").count <= 1 else { throw invalid }
                    if let original = detail.one("InstdAmt") {
                        let candidate = try detailAmount(original)
                        guard instructed == nil || instructed == candidate else { throw invalid }
                        instructed = candidate
                    }
                    if let tx = detail.one("TxAmt") {
                        transactionAmounts.append(try detailAmount(tx))
                    }
                }
            }
            guard transactionAmounts.allSatisfy({ $0 == booked || $0 == instructed }) else { throw invalid }
            if let transaction {
                let values = transaction.children(named: "Amt")
                guard values.count <= 1 else { throw invalid }
                if let value = values.first {
                    guard value.attributes["Ccy"] == currency,
                          exact(value.value, digits: digits) == abs(amount) else { throw invalid }
                }
                let directions = transaction.children(named: "CdtDbtInd")
                guard directions.count <= 1,
                      directions.first.map({ $0.value == entry.one("CdtDbtInd")?.value }) ?? true else { throw invalid }
            }
            guard entry.children(named: "AcctSvcrRef").count <= 1,
                  entry.children(named: "NtryRef").count <= 1 else { throw invalid }
            let reference = entry.one("AcctSvcrRef")?.value ?? entry.one("NtryRef")?.value
            if let reference, !reference.isEmpty, reference != "NOTPROVIDED" {
                guard references.insert(reference).inserted else { throw invalid }
            }
            let remittance = transaction?.one("RmtInf")?.children(named: "Ustrd").map(\.value).joined(separator: " ")
            let note = [remittance, entry.one("AddtlNtryInf")?.value, transaction?.one("AddtlTxInf")?.value, reference]
                .compactMap { $0 }.first { !$0.isEmpty } ?? ""
            var imported = try row(posted, amount: amount, note: note, currency: currency)
            // NtryRef is not guaranteed stable across statements. Only use
            // the account servicer's reference with a validated IBAN.
            let identity = identifier.one("IBAN").flatMap { StatementIdentity.canonicalIBAN($0.value) }.flatMap { iban in
                entry.one("AcctSvcrRef").flatMap { StatementIdentity.make(source: .camt, account: [iban], reference: $0.value) }
            }
            imported.statementProvenance = StatementProvenance(source: .camt, identity: identity,
                booking: StatementBookingEvidence(bookedAmount: booked, isMoneyIn: amount > 0,
                    bookingDay: day, valueDay: valueDay, instructedAmount: instructed))
            imported.lifecycle = .booked
            rows.append(imported)
            amounts.append(amount)
        }
        var evidence: [StatementBalanceEvidence] = []
        if opening != nil || closing != nil {
            guard let opening, let closing else { throw invalid }
            try verify(opening: opening, closing: closing, amounts: amounts)
            // No invented dates from the first/last transaction.
            if let openingDay, let closingDay {
                guard openingDay <= closingDay,
                      rows.allSatisfy({ row in
                          guard let day = row.statementProvenance?.booking?.bookingDay else { return false }
                          return openingDay <= day && day <= closingDay
                      }) else { throw invalid }
                evidence = [
                    .init(source: .camt, kind: .opening, day: openingDay,
                          amount: Money(minorUnits: opening, currencyCode: currency)),
                    .init(source: .camt, kind: .closing, day: closingDay,
                          amount: Money(minorUnits: closing, currencyCode: currency))
                ]
            }
        }
        return CSVImporter.Result(rows: rows, skippedLines: 0, balanceEvidence: evidence)
    }

    private final class XMLNode {
        let name: String
        let namespace: String
        let attributes: [String: String]
        var text = ""
        var children: [XMLNode] = []
        init(_ name: String, _ namespace: String, _ attributes: [String: String]) {
            self.name = name; self.namespace = namespace; self.attributes = attributes
        }
        var value: String { children.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        func children(named name: String) -> [XMLNode] { children.filter { $0.name == name } }
        func one(_ name: String) -> XMLNode? {
            let matches = children(named: name)
            return matches.count == 1 ? matches[0] : nil
        }
    }

    private final class XMLReader: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []
        var failed = false
        var count = 0
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            count += 1
            let namespace = namespaceURI ?? ""
            guard count <= 200_000, stack.count < 32,
                  root == nil || root?.namespace == namespace else { failed = true; parser.abortParsing(); return }
            let node = XMLNode(elementName, namespace, attributeDict)
            if let parent = stack.last { parent.children.append(node) }
            else if root == nil { root = node }
            else { failed = true; parser.abortParsing(); return }
            stack.append(node)
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }
    }

    // MARK: SWIFT MT940 (one complete, unwrapped statement)

    static func parseMT940(_ input: String) throws -> CSVImporter.Result {
        let text = try checkedText(input)
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let tagPattern = try NSRegularExpression(pattern: #"^:([0-9]{2}[A-Z]?):(.*)$"#)
        var fields: [(String, String)] = []
        for line in lines {
            if line == "-", fields.last?.0 == "62F" { continue }
            if let match = tagPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let tag = Range(match.range(at: 1), in: line), let value = Range(match.range(at: 2), in: line) {
                fields.append((String(line[tag]), String(line[value])))
            } else {
                guard fields.last?.0 == "86", !line.hasPrefix(":") else { throw invalid }
                fields[fields.count - 1].1 += " " + line
            }
        }
        guard fields.count >= 6, fields[0].0 == "20", !fields[0].1.isEmpty, fields[1].0 == "25",
              !fields[1].1.isEmpty, fields[2].0 == "28C", fields[3].0 == "60F",
              fields.last?.0 == "62F", fields[2].1.range(of: #"^[0-9]+(?:/1)?$"#, options: .regularExpression) != nil else { throw invalid }
        let balancePattern = try NSRegularExpression(pattern: #"^([CD])([0-9]{6})([A-Z]{3})([0-9]+,[0-9]*)$"#)
        func balance(_ raw: String) throws -> (Int, String, Date) {
            let parts = try captures(raw, pattern: balancePattern, count: 4)
            let code = parts[2]
            guard Locale.commonISOCurrencyCodes.contains(code), let day = mtDate(parts[1]),
                  let units = mtAmount(parts[3], digits: CurrencyInfo.fractionDigits(for: code)) else { throw invalid }
            return (parts[0] == "D" ? -units : units, code, day)
        }
        let start = try balance(fields[3].1)
        let end = try balance(fields[fields.count - 1].1)
        guard start.1 == end.1, start.2 <= end.2 else { throw invalid }
        let digits = CurrencyInfo.fractionDigits(for: start.1)
        let entryPattern = try NSRegularExpression(pattern: #"^([0-9]{6})([0-9]{4})?([CD])([0-9]+,[0-9]*)([NFS][A-Z0-9]{3})(.{1,34})$"#)
        var rows: [ImportedRow] = []
        var amounts: [Int] = []
        var index = 4
        while index < fields.count - 1 {
            try Task.checkCancellation()
            guard fields[index].0 == "61", rows.count < maximumRows else { throw invalid }
            let parts = try captures(fields[index].1, pattern: entryPattern, count: 6)
            guard let valueDay = mtDate(parts[0]), let units = mtAmount(parts[3], digits: digits), units > 0 else { throw invalid }
            // Entry date (MMDD) can differ from value date. Resolve only
            // when its year is uniquely established by the statement period.
            let posted: Date
            if parts[1].isEmpty {
                posted = valueDay
            } else {
                let formatter = CSVImporter.makeFormatter("yyyy")
                let candidates = Set([formatter.string(from: start.2), formatter.string(from: end.2)])
                    .compactMap { date($0 + parts[1], format: "yyyyMMdd") }
                    .filter { $0 >= start.2 && $0 <= end.2 }
                guard candidates.count == 1, let day = candidates.first else { throw invalid }
                posted = day
            }
            guard posted >= start.2, posted <= end.2 else { throw invalid }
            let amount = parts[2] == "D" ? -units : units
            index += 1
            var note = parts[5]
            if index < fields.count - 1, fields[index].0 == "86" {
                note = fields[index].1
                index += 1
            }
            var imported = try row(posted, amount: amount, note: note, currency: start.1)
            let dayFormatter = CSVImporter.makeFormatter("yyyy-MM-dd")
            imported.statementProvenance = StatementProvenance(source: .mt940,
                booking: StatementBookingEvidence(bookedAmount: Money(minorUnits: units, currencyCode: start.1),
                    isMoneyIn: amount > 0, bookingDay: parts[1].isEmpty ? nil : dayFormatter.string(from: posted),
                    valueDay: dayFormatter.string(from: valueDay)))
            imported.lifecycle = .booked
            rows.append(imported)
            amounts.append(amount)
        }
        guard !rows.isEmpty else { throw invalid }
        try verify(opening: start.0, closing: end.0, amounts: amounts)
        let formatter = CSVImporter.makeFormatter("yyyy-MM-dd")
        return CSVImporter.Result(rows: rows, skippedLines: 0, balanceEvidence: [
            .init(source: .mt940, kind: .opening, day: formatter.string(from: start.2),
                  amount: Money(minorUnits: start.0, currencyCode: start.1)),
            .init(source: .mt940, kind: .closing, day: formatter.string(from: end.2),
                  amount: Money(minorUnits: end.0, currencyCode: end.1))
        ])
    }

    private static func mtAmount(_ raw: String, digits: Int) -> Int? {
        var normalized = raw.replacingOccurrences(of: ",", with: ".")
        if normalized.hasSuffix(".") { normalized.removeLast() }
        return exact(normalized, digits: digits)
    }

    // MT940 uses two-digit years. This adapter deliberately supports 2000–2099.
    private static func mtDate(_ raw: String) -> Date? { date("20" + raw, format: "yyyyMMdd") }

    private static func captures(_ raw: String, pattern: NSRegularExpression, count: Int) throws -> [String] {
        guard let match = pattern.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges == count + 1 else { throw invalid }
        return (1...count).map { index in Range(match.range(at: index), in: raw).map { String(raw[$0]) } ?? "" }
    }

    // MARK: QIF (one bank, cash or credit-card export)

    static func parseQIF(_ input: String, fractionDigits: Int) throws -> CSVImporter.Result {
        let text = try checkedText(input)
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard let header = lines.first, ["!Type:Bank", "!Type:Cash", "!Type:CCard"].contains(header) else { throw invalid }
        var records: [[String: String]] = []
        var record: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "^" {
                guard !record.isEmpty, records.count < maximumRows else { throw invalid }
                records.append(record)
                record = [:]
                continue
            }
            guard let field = line.first, "DTUPMLNCA".contains(field) else { throw invalid }
            let key = String(field), value = String(line.dropFirst())
            guard record[key] == nil else { throw invalid }
            record[key] = value
        }
        guard record.isEmpty, !records.isEmpty else { throw invalid }
        // A slash date is accepted only when a single date order fits every
        // transaction. Four-digit years are required to avoid century guessing.
        let formats = ["yyyy-MM-dd", "M/d/yyyy", "d/M/yyyy", "M/d'yyyy", "d/M'yyyy"]
        func qifDate(_ raw: String, format: String) -> Date? {
            if format == "yyyy-MM-dd" { return date(raw) }
            let separator = format.contains("'") ? "'" : "/"
            let normalized = raw.replacingOccurrences(of: "'", with: "/")
            let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].count <= 2, parts[1].count <= 2, parts[2].count == 4,
                  let a = Int(parts[0]), let b = Int(parts[1]),
                  raw.contains(separator) else { return nil }
            let month = format.hasPrefix("M") ? a : b
            let day = format.hasPrefix("M") ? b : a
            guard (1...12).contains(month), (1...31).contains(day) else { return nil }
            return date(String(format: "%@-%02d-%02d", String(parts[2]), month, day))
        }
        let rawDates = records.compactMap { $0["D"] }
        guard rawDates.count == records.count else { throw invalid }
        var possible: [[Date]] = []
        for format in formats {
            let dates = rawDates.compactMap { qifDate($0, format: format) }
            if dates.count == records.count, !possible.contains(dates) { possible.append(dates) }
        }
        guard possible.count == 1, let dates = possible.first else { throw invalid }
        var rows: [ImportedRow] = []
        for (record, posted) in zip(records, dates) {
            try Task.checkCancellation()
            guard let rawAmount = record["T"], let amount = exact(rawAmount, digits: fractionDigits, signed: true),
                  !((record["L"] ?? "").contains("[") || (record["L"] ?? "").contains("]")),
                  (record["P"] ?? "").caseInsensitiveCompare("Opening Balance") != .orderedSame else { throw invalid }
            if let duplicate = record["U"] {
                guard exact(duplicate, digits: fractionDigits, signed: true) == amount else { throw invalid }
            }
            let note = [record["P"], record["M"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            rows.append(try row(posted, amount: amount, note: note, currency: nil))
        }
        return CSVImporter.Result(rows: rows, skippedLines: 0)
    }
}
