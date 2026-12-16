import Foundation

/// Read-only OFX 1.x (SGML) and 2.x (XML) bank/card statements, including
/// QFX exports. No network calls, account credentials, or ledger mutations.
enum OFXImporter {
    static let maximumBytes = 8 * 1024 * 1024

    enum ImportError: Error, Equatable {
        case invalidStatement
        case multipleAccounts
        case corrections
        case duplicateIdentifiers
    }

    static func decode(_ data: Data) -> String? {
        guard data.count <= maximumBytes else { return nil }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    static func parse(_ text: String) throws -> CSVImporter.Result {
        guard text.utf8.count <= maximumBytes,
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !text.localizedCaseInsensitiveContains("<!ENTITY"),
              let start = text.range(of: "<OFX>", options: .caseInsensitive) else {
            throw ImportError.invalidStatement
        }
        let header = String(text[..<start.lowerBound])
        var body = String(text[start.lowerBound...])
        // Only explicitly legacy exports get SGML leaf-tag repair. XML input
        // must be well-formed; never repair a malformed XML transaction.
        if header.localizedCaseInsensitiveContains("OFXHEADER:100") ||
            header.localizedCaseInsensitiveContains("DATA:OFXSGML") {
            let leaves = try NSRegularExpression(pattern: #"(?is)<([A-Z][A-Z0-9_.-]*)>([^<]*)(?=<)"#)
            var repaired = ""
            repaired.reserveCapacity(body.utf8.count)
            var cursor = body.startIndex
            var repairs = 0
            for match in leaves.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                guard let whole = Range(match.range, in: body),
                      let name = Range(match.range(at: 1), in: body),
                      let value = Range(match.range(at: 2), in: body),
                      !body[value].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let closing = "</\(body[name])>"
                if !body[whole.upperBound...].hasPrefix(closing) {
                    repairs += 1
                    guard repairs <= 200_000 else { throw ImportError.invalidStatement }
                    repaired += body[cursor..<whole.upperBound]
                    repaired += closing
                    cursor = whole.upperBound
                }
            }
            repaired += body[cursor...]
            body = repaired
        }

        let delegate = TreeReader()
        let parser = XMLParser(data: Data(body.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.invalid, let root = delegate.root, root.name == "OFX" else {
            throw ImportError.invalidStatement
        }

        // A single import targets one Koppi account. Never mix accounts or
        // treat a brokerage, loan, or other message set as a bank statement.
        let supportedSets: Set<String> = ["SIGNONMSGSRSV1", "BANKMSGSRSV1", "CREDITCARDMSGSRSV1"]
        guard root.children.allSatisfy({ supportedSets.contains($0.name) }) else { throw ImportError.invalidStatement }
        let banks = root.children(named: "BANKMSGSRSV1").flatMap { $0.children(named: "STMTTRNRS") }
        let cards = root.children(named: "CREDITCARDMSGSRSV1").flatMap { $0.children(named: "CCSTMTTRNRS") }
        let responses = banks + cards
        guard responses.count <= 1 else { throw ImportError.multipleAccounts }
        guard let response = responses.first,
              response.one("STATUS")?.one("CODE")?.value == "0" else { throw ImportError.invalidStatement }
        let statements = response.children(named: "STMTRS") + response.children(named: "CCSTMTRS")
        guard statements.count <= 1 else { throw ImportError.multipleAccounts }
        guard let statement = statements.first,
              let code = statement.one("CURDEF")?.value.uppercased(),
              Locale.commonISOCurrencyCodes.contains(code),
              let list = statement.one("BANKTRANLIST") else { throw ImportError.invalidStatement }
        // FITID is only unique within a bank account. Require explicit
        // institution and account identifiers before promoting it to identity.
        let bankAccounts = statement.children(named: "BANKACCTFROM")
        let cardAccounts = statement.children(named: "CCACCTFROM")
        guard bankAccounts.count + cardAccounts.count <= 1 else { throw ImportError.multipleAccounts }
        let institution = root.one("SIGNONMSGSRSV1")?.one("SONRS")?.one("FI")
        var accountScope: [String]?
        if let org = institution?.one("ORG")?.value, let fid = institution?.one("FID")?.value {
            if let bank = bankAccounts.first, let bankID = bank.one("BANKID")?.value,
               let account = bank.one("ACCTID")?.value, let type = bank.one("ACCTTYPE")?.value {
                accountScope = ["bank", org, fid, bankID, account, type]
            } else if let card = cardAccounts.first, let account = card.one("ACCTID")?.value {
                accountScope = ["card", org, fid, account]
            }
        }
        let records = list.children(named: "STMTTRN")
        guard !records.isEmpty else { return CSVImporter.Result(rows: [], skippedLines: 0) }

        let digits = CurrencyInfo.fractionDigits(for: code)
        let dateFormatter = CSVImporter.makeFormatter("yyyyMMdd")
        var rows: [ImportedRow] = []
        var skipped = 0
        var identifiers = Set<String>()
        let knownTypes: Set<String> = ["CREDIT", "DEBIT", "INT", "DIV", "FEE", "SRVCHG", "DEP", "POS",
                                      "CHECK", "PAYMENT", "DIRECTDEP", "DIRECTDEBIT", "REPEATPMT", "OTHER"]
        for record in records {
            // A correction may amend a transaction from an earlier import.
            // Do not ignore it and accidentally add a replacement as new.
            guard record.children(named: "CORRECTFITID").isEmpty,
                  record.children(named: "CORRECTACTION").isEmpty else { throw ImportError.corrections }
            guard let id = record.one("FITID")?.value, !id.isEmpty else {
                skipped += 1
                continue
            }
            guard identifiers.insert(id).inserted else { throw ImportError.duplicateIdentifiers }
            guard let type = record.one("TRNTYPE")?.value.uppercased(), knownTypes.contains(type),
                  record.children(named: "CURRENCY").isEmpty,
                  record.children(named: "ORIGCURRENCY").isEmpty,
                  let rawDate = record.one("DTPOSTED")?.value,
                  let date = postedDate(rawDate, formatter: dateFormatter),
                  let rawAmount = record.one("TRNAMT")?.value,
                  let amount = exactAmount(rawAmount, digits: digits), amount != 0 else {
                skipped += 1
                continue
            }
            let dayFormatter = CSVImporter.makeFormatter("yyyy-MM-dd")
            // Optional malformed or duplicated date evidence is not silently discarded.
            guard record.children(named: "DTUSER").count <= 1,
                  record.children(named: "DTAVAIL").count <= 1 else { skipped += 1; continue }
            let transactionDay = record.one("DTUSER").flatMap { postedDate($0.value, formatter: dateFormatter) }
            let availableDay = record.one("DTAVAIL").flatMap { postedDate($0.value, formatter: dateFormatter) }
            guard record.one("DTUSER") == nil || transactionDay != nil,
                  record.one("DTAVAIL") == nil || availableDay != nil else { skipped += 1; continue }
            let evidence = StatementBookingEvidence(bookedAmount: Money(minorUnits: abs(amount), currencyCode: code),
                isMoneyIn: amount > 0, bookingDay: dayFormatter.string(from: date),
                transactionDay: transactionDay.map { dayFormatter.string(from: $0) },
                availableDay: availableDay.map { dayFormatter.string(from: $0) })
            let note = [record.one("NAME")?.value, record.one("MEMO")?.value]
                .compactMap { $0 }.first { !$0.isEmpty } ?? ""
            let identity = accountScope.flatMap { StatementIdentity.make(source: .ofx, account: $0, reference: id) }
            rows.append(ImportedRow(date: date, minorUnits: abs(amount), isMoneyIn: amount > 0,
                                    note: note, category: amount > 0 ? .income : SpokenPaymentParser.guessCategory(for: note.lowercased()),
                                    currencyCode: code, statementProvenance: StatementProvenance(source: .ofx, identity: identity, booking: evidence), lifecycle: .booked))
        }
        return CSVImporter.Result(rows: rows, skippedLines: skipped)
    }

    /// OFX posting date is the bank's calendar day, not a device-timezone
    /// conversion of its optional timestamp.
    private static func postedDate(_ raw: String, formatter: DateFormatter) -> Date? {
        // A date-only booking is valid. If the source supplies a time, its
        // clock fields must also be valid even though the ledger uses the day.
        guard raw.range(of: #"^[0-9]{8}(?:(?:[01][0-9]|2[0-3])[0-5][0-9][0-5][0-9](?:\.[0-9]+)?(?:\[[^\]\r\n]+\])?)?$"#,
                        options: .regularExpression) != nil else { return nil }
        let day = String(raw.prefix(8))
        guard let date = formatter.date(from: day), formatter.string(from: date) == day else { return nil }
        return date
    }

    private static func exactAmount(_ raw: String, digits: Int) -> Int? {
        guard (0...9).contains(digits),
              raw.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        let negative = raw.hasPrefix("-")
        let unsigned = raw.hasPrefix("-") || raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
        let parts = unsigned.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.dropFirst(digits).allSatisfy({ $0 == "0" }) else { return nil }
        let minor = String(whole) + String(fraction.prefix(digits)) + String(repeating: "0", count: max(0, digits - fraction.count))
        guard let value = Int(minor) else { return nil }
        return negative ? -value : value
    }

    private final class Node {
        let name: String
        var text = ""
        var children: [Node] = []
        init(_ name: String) { self.name = name }
        var value: String { children.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        func children(named name: String) -> [Node] { children.filter { $0.name == name } }
        func one(_ name: String) -> Node? {
            let matches = children(named: name)
            return matches.count == 1 ? matches[0] : nil
        }
    }

    private final class TreeReader: NSObject, XMLParserDelegate {
        var root: Node?
        var invalid = false
        private var stack: [Node] = []
        private var count = 0

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            count += 1
            guard count <= 200_000, stack.count < 32 else {
                invalid = true
                parser.abortParsing()
                return
            }
            let node = Node(elementName.uppercased())
            if let parent = stack.last { parent.children.append(node) }
            else if root == nil { root = node }
            else { invalid = true; parser.abortParsing(); return }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let value = String(data: CDATABlock, encoding: .utf8) else {
                invalid = true
                parser.abortParsing()
                return
            }
            stack.last?.text += value
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if stack.last?.name == elementName.uppercased() { stack.removeLast() }
            else { invalid = true; parser.abortParsing() }
        }
    }
}
