import Foundation
import CoreFoundation
import OSLog

/// Reads payments from CSV exports of banks and other money apps.
///
/// - Delimiter: comma, semicolon or tab, whichever the header uses most.
/// - Columns are found by recognized header aliases, in any order:
///   date; amount, or separate debit/credit (paid out/paid in); description;
///   category; type (expense/income).
/// - Amounts: "£1,234.56", "1 234,56 ₸", "-12.50", "(12.50)".
/// - Dates: ISO, dd/MM/yyyy, MM/dd/yyyy, dd.MM.yyyy. The first format that reads
///   every row wins, else the one that reads most, so 03/04 is decided by the whole file, not guessed per row.
enum CSVImporter {
    private static let performanceSignposter = OSSignposter(subsystem: "com.dantopspin.moneyapp", category: "Performance")
    struct Result: Sendable {
        var rows: [ImportedRow]
        /// Lines that couldn't be read (no date or no amount).
        var skippedLines: Int
        var walletProvider: WalletProvider? = nil
        var bankProvider: BankProvider? = nil
        var balanceEvidence: [StatementBalanceEvidence] = []
    }

    enum BankProvider: String, Sendable {
        case revolut = "Revolut"
        case n26 = "N26"
    }

    enum WalletProvider: String, Sendable {
        case alipay = "Alipay"
        case wechat = "WeChat Pay"
    }

    enum ImportError: Error, Equatable {
        case empty
        case noDateColumn
        case noAmountColumn
        case ambiguousAmounts
        case unreadableDates
        case unsafeWalletStatement
    }

    /// Explicit, file-local column assignments. Never inferred from a bank name.
    struct Mapping: Equatable, Sendable {
        var date: Int?
        var amount: Int?
        var debit: Int?
        var credit: Int?
        var note: Int?
        var category: Int?
        var type: Int?
        var currency: Int?
        var dateFormat: String?

        var indices: [Int] {
            [date, amount, debit, credit, note, category, type, currency].compactMap { $0 }
        }

        func isValid(columnCount: Int) -> Bool {
            date != nil &&
            (amount != nil ? debit == nil && credit == nil : debit != nil || credit != nil) &&
            indices.allSatisfy { (0..<columnCount).contains($0) } &&
            Set(indices).count == indices.count &&
            (dateFormat.map { CSVImporter.dateFormats.contains($0) } ?? true)
        }
    }

    struct Inspection: Sendable {
        let headers: [String]
        let suggested: Mapping
    }

    static func inspect(_ text: String) -> Inspection? {
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        guard walletHeader(in: text) == nil else { return nil }
        let table = tableStart(in: text)
        guard !table.ambiguous, bankHeader(in: table.text) == nil else { return nil }
        let headers = fields(of: table.header, delimiter: table.delimiter)
        guard headers.count >= 2, !looksLikeDataRow(headers) else { return nil }
        let columns = Columns(header: headers.map { $0.lowercased().trimmingCharacters(in: .whitespaces) })
        return Inspection(headers: headers, suggested: Mapping(
            date: columns.date, amount: columns.ambiguousAmounts ? nil : columns.amount,
            debit: columns.ambiguousAmounts ? nil : columns.debit, credit: columns.ambiguousAmounts ? nil : columns.credit,
            note: columns.note, category: columns.category, type: columns.ambiguousDirection ? nil : columns.type, currency: columns.currency
        ))
    }

    static func parse(_ text: String, fractionDigits: Int, customCategories: [CustomCategory] = [],
                      mapping: Mapping? = nil) throws(ImportError) -> Result {
        let interval = performanceSignposter.beginInterval("CSVParse", id: performanceSignposter.makeSignpostID())
        defer { performanceSignposter.endInterval("CSVParse", interval) }
        // Cancelled import workers never publish a parse result. Preserve
        // the typed error contract instead of returning partial rows.
        guard !Task.isCancelled else { throw .ambiguousAmounts }
        // UTF-8 spreadsheet exports may start with a byte-order mark.
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        if let header = walletHeader(in: text) {
            guard mapping == nil else { throw .unsafeWalletStatement }
            return try parseWallet(text, header: header)
        }
        let table = tableStart(in: text)
        guard !table.ambiguous else { throw .ambiguousAmounts }
        if let header = bankHeader(in: table.text) {
            guard mapping == nil else { throw .ambiguousAmounts }
            return try parseBank(table.text, header: header)
        }
        let delimiter = table.delimiter
        let scan = scanRecords(in: table.text, delimiter: delimiter, honorCancellation: true)
        guard scan.complete else { throw .ambiguousAmounts }
        let lines = scan.records
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let headerLine = lines.first, lines.count > 1 else { throw .empty }

        let rawHeader = fields(of: headerLine, delimiter: delimiter)
        guard !looksLikeDataRow(rawHeader) else { throw .noDateColumn }
        let header = rawHeader.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        let columns: Columns
        if let mapping {
            guard mapping.isValid(columnCount: header.count) else { throw .ambiguousAmounts }
            let detected = Columns(header: header)
            guard !detected.ambiguousDirection,
                  !detected.explicitDirection || mapping.type == detected.type else { throw .ambiguousAmounts }
            columns = Columns(header: header, mapping: mapping)
        } else {
            columns = Columns(header: header)
        }
        let isKoppiExport = header.last == "koppi csv v1"
        func textField(_ value: String) -> String {
            isKoppiExport ? CSVExporter.unprotectText(value) : value
        }
        guard let dateColumn = columns.date else { throw .noDateColumn }
        guard !columns.ambiguousAmounts, !columns.ambiguousDirection else { throw .ambiguousAmounts }
        guard columns.amount != nil || columns.debit != nil || columns.credit != nil else { throw .noAmountColumn }

        var records: [[String]] = []
        records.reserveCapacity(lines.count - 1)
        for line in lines.dropFirst() {
            guard !Task.isCancelled else { throw .ambiguousAmounts }
            records.append(fields(of: line, delimiter: delimiter))
        }
        let rawDates = records.map { $0[safe: dateColumn] ?? "" }
        guard let dateFormat = mapping?.dateFormat ?? chooseDateFormat(for: rawDates.filter { !$0.isEmpty }) else { throw .unreadableDates }

        let dateFormatter = makeFormatter(dateFormat)
        var rows: [ImportedRow] = []
        var skipped = 0
        for record in records {
            guard !Task.isCancelled else { throw .ambiguousAmounts }
            guard record.count == header.count else { skipped += 1; continue }
            let type = columns.type.flatMap { record[safe: $0] }?.lowercased() ?? ""
            // A single-card CSV import cannot safely reconstruct both sides of a transfer.
            if ["move", "transfer", "internal transfer", "перевод", "аударым", "ішкі аударым", "virement", "virement interne", "transfert", "transfert interne",
                "überweisung", "umbuchung", "interne überweisung", "transferencia", "transferencia interna",
                "bonifico", "giroconto", "przelew", "przelew wewnętrzny"].contains(type.trimmingCharacters(in: .whitespacesAndNewlines)) {
                skipped += 1
                continue
            }
            let code = columns.currency.flatMap { record[safe: $0] }?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let code, !code.isEmpty, !Locale.commonISOCurrencyCodes.contains(code) {
                skipped += 1
                continue
            }
            if let declared = columns.amountCurrency, let code, !code.isEmpty, code != declared {
                skipped += 1
                continue
            }
            let sourceCurrency = code.flatMap { $0.isEmpty ? nil : $0 } ?? columns.amountCurrency
            let digits = sourceCurrency.map { CurrencyInfo.fractionDigits(for: $0) } ?? fractionDigits
            guard
                let date = dateFormatter.date(from: (record[safe: dateColumn] ?? "").trimmingCharacters(in: .whitespaces)),
                let signed = signedAmount(record, columns: columns, fractionDigits: digits, decimalCommaPreferred: delimiter == ";"),
                signed != 0
            else {
                skipped += 1
                continue
            }
            let note = textField(columns.note.flatMap { record[safe: $0] } ?? "")
            let categoryText = textField(columns.category.flatMap { record[safe: $0] } ?? "").lowercased()
            let isIn = signed > 0
            let normalized = categoryText.trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = customCategories.first { $0.isIncome == isIn && $0.name.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            let builtIn = (isIn ? SpendCategory.incoming : SpendCategory.spending).first {
                String(localized: $0.title).caseInsensitiveCompare(normalized) == .orderedSame || $0.rawValue.caseInsensitiveCompare(normalized) == .orderedSame
            }
            let category: SpendCategory = custom?.category ?? builtIn ?? (isIn ? .income : SpokenPaymentParser.guessCategory(for: (categoryText + " " + note).lowercased()))
            rows.append(ImportedRow(date: date, minorUnits: abs(signed), isMoneyIn: isIn, note: note, category: category, currencyCode: sourceCurrency))
        }
        return Result(rows: rows, skippedLines: skipped)
    }

    /// Decode common spreadsheet encodings, preferring explicit BOMs.
    static func decode(_ data: Data) -> String? {
        // UTF-32 LE shares the UTF-16 LE prefix: match longer marks first.
        // Once a mark declares an encoding, malformed payloads must not fall
        // through to an unrelated legacy encoding and become plausible rows.
        let formats: [(mark: [UInt8], encoding: String.Encoding, width: Int)] = [
            ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian, 4),
            ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian, 4),
            ([0xEF, 0xBB, 0xBF], .utf8, 1),
            ([0xFF, 0xFE], .utf16LittleEndian, 2),
            ([0xFE, 0xFF], .utf16BigEndian, 2)
        ]
        if let format = formats.first(where: { data.starts(with: $0.mark) }) {
            let payload = data.dropFirst(format.mark.count)
            guard !payload.isEmpty, payload.count % format.width == 0,
                  let decoded = String(data: payload, encoding: format.encoding),
                  !decoded.contains("\0"),
                  decoded.data(using: format.encoding) == payload else { return nil }
            return decoded
        }
        if data.contains(0) {
            if let text = String(data: data, encoding: .utf16LittleEndian), text.contains("\n"), !text.contains("\0") { return text }
            if let text = String(data: data, encoding: .utf16BigEndian), text.contains("\n"), !text.contains("\0") { return text }
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        // GB18030 is ambiguous with other legacy byte encodings. Only select
        // it when a recognized, complete Chinese wallet header corroborates it.
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let chinese = String(data: data, encoding: String.Encoding(rawValue: gb)),
           let header = walletHeader(in: chinese), header.isComplete { return chinese }
        return String(data: data, encoding: .windowsCP1251)
    }

    // MARK: Bank profiles

    private struct BankHeader {
        let provider: BankProvider
        let columns: [String]
        let isComplete: Bool
    }

    /// Recognize the documented column sets, not filenames. A partial signature
    /// is intentionally ineligible for generic mapping or sign inference.
    private static func bankHeader(in text: String) -> BankHeader? {
        guard let first = text.split(whereSeparator: \.isNewline).first else { return nil }
        let fields = Self.fields(of: String(first), delimiter: detectDelimiter(String(first))).map {
            $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let labels = Set(fields)
        let revolut: Set<String> = ["type", "product", "started date", "completed date", "description",
            "amount", "fee", "currency", "state", "balance"]
        let n26: Set<String> = ["booking date", "value date", "partner name", "partner iban", "type",
            "payment reference", "account name", "amount (eur)", "original amount", "original currency", "exchange rate"]
        let n26Legacy: Set<String> = ["date", "payee", "account number", "transaction type", "payment reference",
            "amount (eur)", "amount (foreign currency)", "type foreign currency", "exchange rate"]
        if (labels.contains("started date") || labels.contains("completed date")) &&
            labels.intersection(["state", "product", "fee"]).count >= 2 {
            return BankHeader(provider: .revolut, columns: fields,
                              isComplete: fields.count == labels.count && labels == revolut)
        }
        if (labels.contains("partner iban") && (labels.contains("booking date") || labels.contains("original currency"))) ||
            (labels.contains("type foreign currency") && labels.contains("amount (eur)")) ||
            (labels.contains("original amount") && labels.contains("original currency") && labels.contains("amount (eur)")) ||
            (labels.contains("betrag (fremdwährung)") && labels.contains("betrag (eur)") && labels.contains("wechselkurs")) ||
            (labels.contains("montant (devise étrangère)") && labels.contains("montant (eur)") && labels.contains("taux de conversion")) {
            let base = labels.subtracting(["category"])
            return BankHeader(provider: .n26, columns: fields,
                              isComplete: fields.count == labels.count && (base == n26 || base == n26Legacy))
        }
        return nil
    }

    /// Strict provider numeric fields: no currency symbols, grouping, rounding,
    /// inferred exchange rates or unrelated reference digits.
    private static func bankUnits(_ raw: String, currency: String) -> Int? {
        guard Locale.commonISOCurrencyCodes.contains(currency),
              raw.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        let digits = CurrencyInfo.fractionDigits(for: currency)
        guard (0...9).contains(digits) else { return nil }
        let negative = raw.hasPrefix("-")
        let unsigned = raw.hasPrefix("-") || raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
        let parts = unsigned.split(separator: ".")
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.dropFirst(digits).allSatisfy({ $0 == "0" }),
              let value = Int(String(parts[0]) + String(fraction.prefix(digits)) +
                String(repeating: "0", count: max(0, digits - fraction.count))) else { return nil }
        return negative ? -value : value
    }

    private static func parseBank(_ text: String, header: BankHeader) throws(ImportError) -> Result {
        guard header.isComplete, text.utf8.count <= OFXImporter.maximumBytes,
              !text.contains("\0") else { throw .ambiguousAmounts }
        // Only the documented comma-delimited profiles are supported.
        let records = splitRecords(in: text, delimiter: ",").filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard records.count > 1, records.count <= 10_001,
              let rawHeader = records.first, let checkedHeader = strictWalletFields(rawHeader),
              checkedHeader.map({ $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }) == header.columns
        else { throw .ambiguousAmounts }
        let columns = Dictionary(uniqueKeysWithValues: header.columns.enumerated().map { ($0.element, $0.offset) })
        let dayFormatter = makeFormatter("yyyy-MM-dd")
        let timeFormatter = makeFormatter("yyyy-MM-dd HH:mm:ss")
        // Bank-local timestamps carry no offset; validate clock syntax in a
        // fixed timezone rather than inventing a device-local DST transition.
        timeFormatter.timeZone = .gmt
        func day(_ raw: String, timestamp: Bool) -> String? {
            let formatter = timestamp ? timeFormatter : dayFormatter
            guard let parsed = formatter.date(from: raw), formatter.string(from: parsed) == raw else { return nil }
            let result = String(raw.prefix(10))
            return StatementBookingEvidence.validDay(result) ? result : nil
        }
        var rows: [ImportedRow] = []
        var skipped = 0
        var accountNames = Set<String>()
        var currencies = Set<String>()
        for record in records.dropFirst() {
            guard !Task.isCancelled, let values = strictWalletFields(record),
                  values.count == header.columns.count else { throw .ambiguousAmounts }
            func value(_ name: String) -> String { columns[name].map { values[$0] } ?? "" }
            let currency: String
            let units: Int
            let note: String
            let booking: String
            var transactionDay: String?
            var valueDay: String?
            var original: Money?
            switch header.provider {
            case .revolut:
                currency = value("currency").uppercased()
                guard Locale.commonISOCurrencyCodes.contains(currency) else { throw .ambiguousAmounts }
                currencies.insert(currency)
                let type = value("type").uppercased()
                // Transfers, cash top-ups, exchanges, vaults and nonzero fees
                // require separate financial semantics; never guess their effect.
                guard value("product").lowercased() == "current",
                      value("state").uppercased() == "COMPLETED",
                      let amount = bankUnits(value("amount"), currency: currency), amount != 0,
                      bankUnits(value("fee"), currency: currency) == 0,
                      (type == "CARD_PAYMENT" || type == "FEE") && amount < 0 ||
                        type == "CARD_REFUND" && amount > 0,
                      let posted = day(value("completed date"), timestamp: true),
                      let started = day(value("started date"), timestamp: true),
                      started <= posted else { skipped += 1; continue }
                units = amount
                booking = posted
                transactionDay = started
                note = value("description")
            case .n26:
                currency = "EUR"
                let modern = columns["booking date"] != nil
                let account = value("account name")
                if modern {
                    guard !account.isEmpty else { throw .ambiguousAmounts }
                    accountNames.insert(account)
                }
                let type = value(modern ? "type" : "transaction type").lowercased()
                guard let amount = bankUnits(value("amount (eur)"), currency: currency), amount != 0,
                      (["mastercard payment", "card payment"].contains(type) && amount < 0) ||
                      (["mastercard refund", "card refund"].contains(type) && amount > 0),
                      let posted = day(value(modern ? "booking date" : "date"), timestamp: false)
                else { skipped += 1; continue }
                if modern {
                    guard let effective = day(value("value date"), timestamp: false) else { skipped += 1; continue }
                    valueDay = effective
                }
                let foreign = value(modern ? "original amount" : "amount (foreign currency)")
                let code = value(modern ? "original currency" : "type foreign currency").uppercased()
                if !foreign.isEmpty || !code.isEmpty {
                    guard let foreignUnits = bankUnits(foreign, currency: code), foreignUnits != 0,
                          code != currency || abs(foreignUnits) == abs(amount) else { skipped += 1; continue }
                    original = Money(minorUnits: abs(foreignUnits), currencyCode: code)
                }
                units = amount
                booking = posted
                // Do not persist counterpart IBAN, account name, or raw reference.
                note = value(modern ? "partner name" : "payee")
            }
            guard !note.isEmpty, !note.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  let date = dayFormatter.date(from: booking) else { skipped += 1; continue }
            let booked = Money(minorUnits: abs(units), currencyCode: currency)
            let evidence = StatementBookingEvidence(bookedAmount: booked, isMoneyIn: units > 0,
                bookingDay: booking, transactionDay: transactionDay, valueDay: valueDay, originalAmount: original)
            rows.append(ImportedRow(date: date, minorUnits: booked.minorUnits, isMoneyIn: units > 0, note: note,
                category: units > 0 ? .income : SpokenPaymentParser.guessCategory(for: note.lowercased()),
                currencyCode: currency, statementProvenance: .init(source: .csv, booking: evidence), lifecycle: .booked))
        }
        guard accountNames.count <= 1, currencies.count <= 1 else { throw .ambiguousAmounts }
        return Result(rows: rows, skippedLines: skipped, bankProvider: header.provider)
    }

    // MARK: Provider profiles (wallet-funded CSV movements only)

    private struct WalletHeader {
        let provider: WalletProvider
        let start: String.Index
        let columns: [String]
        let isComplete: Bool
    }

    /// Recognize structural column signatures, not a filename or bank-name
    /// substring. Scan a bounded preamble; a partial signature never falls
    /// through to generic amount/sign inference or manual column mapping.
    private static func walletHeader(in text: String) -> WalletHeader? {
        let alipay = Set(["交易时间", "交易分类", "交易对方", "对方账号", "商品说明", "收/支",
                          "金额", "收/付款方式", "交易状态", "交易订单号", "商家订单号", "备注"])
        let wechat = Set(["交易时间", "交易类型", "交易对方", "商品", "收/支", "金额(元)",
                          "支付方式", "当前状态", "交易单号", "商户单号", "备注"])
        let prefix = text.prefix(65_536)
        for line in prefix.split(maxSplits: 64, omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(64) {
            var fields = Self.fields(of: String(line), delimiter: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            }
            while fields.last == "" { fields.removeLast() }
            let labels = Set(fields)
            let provider: WalletProvider
            let expected: Set<String>
            if labels.contains("交易订单号") && (labels.contains("交易状态") || labels.contains("收/付款方式")) {
                provider = .alipay
                expected = alipay
            } else if labels.contains("交易单号") && (labels.contains("当前状态") || labels.contains("支付方式")) {
                provider = .wechat
                expected = wechat
            } else { continue }
            return WalletHeader(provider: provider, start: line.startIndex, columns: fields,
                                isComplete: fields.count == expected.count && labels == expected)
        }
        return nil
    }

    private static func parseWallet(_ text: String, header: WalletHeader) throws(ImportError) -> Result {
        guard header.isComplete, text.utf8.count <= OFXImporter.maximumBytes,
              !text.contains("\0") else { throw .unsafeWalletStatement }
        let records = splitRecords(in: String(text[header.start...]), delimiter: ",")
        guard records.count <= 10_002 else { throw .unsafeWalletStatement }
        let formatter = makeFormatter("yyyy-MM-dd HH:mm:ss")
        formatter.timeZone = TimeZone(secondsFromGMT: 28_800)
        let dayFormatter = makeFormatter("yyyy-MM-dd")
        let columns = Dictionary(uniqueKeysWithValues: header.columns.enumerated().map { ($0.element, $0.offset) })
        var rows: [ImportedRow] = []
        var skipped = 0
        var references = Set<String>()
        let expenseCategories: Set<String> = ["餐饮美食", "日用百货", "交通出行", "服饰装扮",
            "生活缴费", "住房物业", "文化休闲", "医疗健康", "教育培训", "美容美发", "数码电器",
            "运动户外", "母婴亲子", "家居家装", "爱车养车", "宠物", "酒店旅游"]
        for record in records.dropFirst() where !record.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard !Task.isCancelled else { throw .unsafeWalletStatement }
            guard var values = strictWalletFields(record) else { throw .unsafeWalletStatement }
            // Alipay sometimes appends one empty terminal column.
            if values.count == header.columns.count + 1 && values.last == "" { values.removeLast() }
            guard values.count == header.columns.count else { skipped += 1; continue }
            func value(_ name: String) -> String { columns[name].map { values[$0] } ?? "" }
            let reference = value(header.provider == .alipay ? "交易订单号" : "交易单号")
            // Never copy raw order numbers, counterpart accounts or payment
            // methods into the ledger. Without verified account scope these
            // identifiers cannot become authoritative cross-file identities.
            guard !reference.isEmpty, reference != "/", reference.utf8.count <= 512 else { skipped += 1; continue }
            guard references.insert(reference).inserted else { throw .unsafeWalletStatement }
            let direction = value("收/支")
            let incoming: Bool
            switch header.provider {
            case .alipay:
                guard value("收/付款方式") == "余额", value("交易状态") == "交易成功",
                      direction == "支出", expenseCategories.contains(value("交易分类")) else { skipped += 1; continue }
                incoming = false
            case .wechat:
                guard value("支付方式") == "零钱" else { skipped += 1; continue }
                if value("交易类型") == "商户消费", direction == "支出", value("当前状态") == "支付成功" {
                    incoming = false
                } else if value("交易类型") == "二维码收款", direction == "收入", value("当前状态") == "已收款" {
                    incoming = true
                } else { skipped += 1; continue }
            }
            let timestamp = value("交易时间")
            // Preserve the source calendar day, as with OFX. Do not shift a
            // Chinese midnight purchase to the preceding device-local day.
            guard let parsed = formatter.date(from: timestamp), formatter.string(from: parsed) == timestamp,
                  let day = dayFormatter.date(from: String(timestamp.prefix(10))),
                  let units = walletMinorUnits(value(header.provider == .alipay ? "金额" : "金额(元)")) else {
                skipped += 1
                continue
            }
            let merchant = value("交易对方")
            let item = value(header.provider == .alipay ? "商品说明" : "商品")
            let note = merchant.isEmpty || merchant == "/" ? item : merchant
            guard !note.isEmpty, note != "/", !note.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                skipped += 1
                continue
            }
            rows.append(ImportedRow(date: day, minorUnits: units, isMoneyIn: incoming, note: note,
                category: incoming ? .income : SpokenPaymentParser.guessCategory(for: note.lowercased()),
                currencyCode: "CNY", lifecycle: .booked))
        }
        return Result(rows: rows, skippedLines: skipped, walletProvider: header.provider)
    }

    /// Provider statements must not use the generic CSV parser's tolerance
    /// for malformed quotes. Otherwise a broken row could consume later rows.
    private static func strictWalletFields(_ record: String) -> [String]? {
        enum State { case leading, unquoted, quoted, closed }
        var state = State.leading
        var result: [String] = []
        var value = ""
        var index = record.startIndex
        func finish() {
            result.append(value.trimmingCharacters(in: .whitespaces))
            value = ""
            state = .leading
        }
        while index < record.endIndex {
            let char = record[index]
            switch state {
            case .leading:
                if char == "," { finish() }
                else if char == "\"" { state = .quoted }
                else if char.isNewline { return nil }
                else if char == " " || char == "\t" { value.append(char) }
                else { state = .unquoted; value.append(char) }
            case .unquoted:
                if char == "," { finish() }
                else if char == "\"" || char.isNewline { return nil }
                else { value.append(char) }
            case .quoted:
                if char == "\"" {
                    let next = record.index(after: index)
                    if next < record.endIndex && record[next] == "\"" {
                        value.append("\"")
                        index = next
                    } else { state = .closed }
                } else { value.append(char) }
            case .closed:
                if char == "," { finish() }
                else if char != " " && char != "\t" { return nil }
            }
            index = record.index(after: index)
        }
        guard state != .quoted else { return nil }
        finish()
        return result
    }

    /// Strict positive CNY major units. No grouping, guessing, floats,
    /// references, ambiguous currency codes or sub-fen rounding.
    private static func walletMinorUnits(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = trimmed.hasPrefix("¥") || trimmed.hasPrefix("￥") ? String(trimmed.dropFirst()) : trimmed
        guard number.range(of: #"^[0-9]+(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil else { return nil }
        let parts = number.split(separator: ".")
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard let units = Int(String(parts[0]) + fraction + String(repeating: "0", count: 2 - fraction.count)), units > 0 else { return nil }
        return units
    }

    // MARK: Columns

    struct Columns {
        var hasRecognizedDate = false
        var date: Int?
        var amount: Int?
        var amountCurrency: String?
        var ambiguousAmounts = false
        var debit: Int?
        var credit: Int?
        var note: Int?
        var category: Int?
        var type: Int?
        var explicitDirection = false
        var ambiguousDirection = false
        var currency: Int?

        private static let directionHeaders: Set<String> = [
            "dr/cr", "cr/dr", "dr cr", "cr dr", "debit/credit", "credit/debit",
            "debit credit indicator", "credit debit indicator", "direction",
            "debit/credit indicator", "credit/debit indicator", "d/c indicator"
        ]

        private static func isDirectionHeader(_ field: String) -> Bool {
            directionHeaders.contains(field.split { $0.isWhitespace || $0 == "_" || $0 == "-" }.joined(separator: " "))
        }

        init(header: [String]) {
            let labels = header.map { field in
                field.split { $0.isWhitespace || $0 == "_" || $0 == "-" }.joined(separator: " ")
            }
            func find(_ names: [String]) -> Int? {
                labels.firstIndex { field in names.contains(field) }
                    ?? labels.firstIndex { field in names.contains { field.contains($0) } }
            }
            let dateLabels: Set<String> = ["date", "transaction date", "completed date", "started date", "posted",
                "posting date", "post date", "booking date", "value date", "дата", "дата операции", "дата проводки",
                "күні", "операция күні", "date de transaction", "date de l’opération", "date de l'opération",
                "datum", "buchungstag", "buchungsdatum", "wertstellung", "fecha", "fecha operación", "fecha valor",
                "data", "data operazione", "data contabile", "data księgowania"]
            let dates = labels.indices.filter { dateLabels.contains(labels[$0]) }
            hasRecognizedDate = !dates.isEmpty
            // Multiple date columns require an explicit choice, not first-column wins.
            date = dates.count == 1 ? dates.first : nil
            // Never infer a monetary field from an account name such as "Credit Card".
            var units: [Int: String] = [:]
            let normalized = header.enumerated().map { index, field in
                let (name, unit) = Self.splitUnit(field)
                units[index] = unit
                return name
            }
            func matches(_ names: Set<String>) -> [Int] {
                normalized.indices.filter { names.contains(normalized[$0]) }
            }
            let debits = matches(["debit", "debit amount", "paid out", "money out", "withdrawal", "withdrawal amount", "расход", "списание", "сумма списания", "шығыс", "шығыс сомасы", "débit", "debit", "montant du débit", "retrait", "soll", "belastung", "cargo", "adeudo", "uscite", "obciążenie"])
            let credits = matches(["credit", "credit amount", "paid in", "money in", "deposit", "deposit amount", "приход", "зачисление", "сумма зачисления", "кіріс", "кіріс сомасы", "crédit", "montant du crédit", "dépôt", "haben", "gutschrift", "abono", "entrate", "uznanie"])
            let amounts = matches(["amount", "transaction amount", "payment amount", "signed amount", "sum", "value", "сумма", "сумма операции", "сома", "операция сомасы", "montant", "montant de la transaction", "betrag", "umsatz", "importe", "importo", "kwota"])
            debit = debits.first
            credit = credits.first
            // Some banks (Monzo) repeat a signed amount as an in/out pair. The pair alone
            // says both how much and which way.
            let hasPair = debit != nil && credit != nil
            amount = hasPair ? nil : amounts.first
            let used = debits + credits + (hasPair ? [] : amounts)
            let codes = Set(used.compactMap { units[$0] })
            amountCurrency = codes.first
            ambiguousAmounts = codes.count > 1 || debits.count > 1 || credits.count > 1 || (!hasPair && amounts.count > 1)
                || (amount != nil && (credit != nil || debit != nil))
            note = find(["description", "transaction description", "merchant", "payee", "name", "note", "details", "reference", "memo", "описание", "назначение", "сипаттама", "төлем мақсаты", "libellé", "bénéficiaire", "verwendungszweck", "beschreibung", "empfänger", "concepto", "descripción", "descrizione", "opis"])
            category = find(["category", "what for", "категория", "санат", "catégorie"])
            let directions = labels.indices.filter { Self.isDirectionHeader(labels[$0]) }
            if directions.isEmpty {
                type = find(["type", "transaction type", "тип", "түрі", "операция түрі", "type de transaction"])
            } else {
                type = directions.count == 1 ? directions.first : nil
                explicitDirection = true
                ambiguousDirection = directions.count > 1
            }
            currency = labels.firstIndex { ["currency", "currency code", "валюта", "валюта коды", "devise", "code devise", "währung", "moneda", "divisa", "valuta", "waluta"].contains($0) }
        }

        init(header: [String], mapping: Mapping) {
            date = mapping.date
            amount = mapping.amount
            debit = mapping.debit
            credit = mapping.credit
            note = mapping.note
            category = mapping.category
            type = mapping.type
            explicitDirection = mapping.type.map { Self.isDirectionHeader(header[$0]) } ?? false
            currency = mapping.currency
            let monetary = [amount, debit, credit].compactMap { $0 }
            let codes = Set(monetary.compactMap { Self.splitUnit(header[$0]).currency })
            amountCurrency = codes.first
            ambiguousAmounts = codes.count > 1
        }

        /// "amount (usd)", "amount usd" and "amount ($)" are all "amount"; a code also
        /// says what the column is in. Any other suffix stays part of the name.
        private static func splitUnit(_ field: String) -> (name: String, currency: String?) {
            var words = field
                .replacing("(", with: " (").replacing("[", with: " [")
                .split { $0.isWhitespace || $0 == "_" || $0 == "-" }
                .map(String.init)
            guard words.count > 1, let suffix = words.last else { return (words.joined(separator: " "), nil) }
            let unit = suffix.trimmingCharacters(in: CharacterSet(charactersIn: "()[]")).uppercased()
            let isCode = Locale.commonISOCurrencyCodes.contains(unit)
            let isSign = unit.count == 1 && unit.unicodeScalars.allSatisfy { $0.properties.generalCategory == .currencySymbol }
            if isCode || isSign { words.removeLast() }
            return (words.joined(separator: " "), isCode ? unit : nil)
        }
    }

    /// Only explicit, documented direction tokens are interpreted as such.
    /// Unrecognized values in an explicitly named direction column must not
    /// silently turn an unsigned debit into income.
    private static func direction(_ raw: String) -> Bool? {
        let value = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["dr", "d", "debit", "débit", "expense", "spending", "out", "money out", "paid out",
            "dépense", "retrait", "расход", "списание", "шығыс", "soll", "cargo", "adeudo", "uscite", "obciążenie"].contains(value) {
            return false
        }
        if ["cr", "c", "credit", "crédit", "income", "in", "money in", "paid in",
            "revenu", "dépôt", "доход", "зачисление", "кіріс", "haben", "abono", "entrate", "uznanie"].contains(value) {
            return true
        }
        return nil
    }

    /// Money out is negative, money in positive.
    static func signedAmount(_ record: [String], columns: Columns, fractionDigits: Int, decimalCommaPreferred: Bool = false) -> Int? {
        if columns.debit != nil || columns.credit != nil {
            func value(_ index: Int?) -> Int? {
                guard let index, let field = record[safe: index], !field.isEmpty, field != "-" else { return 0 }
                return parseAmount(field, fractionDigits: fractionDigits, decimalCommaPreferred: decimalCommaPreferred)
            }
            guard let debit = value(columns.debit), let credit = value(columns.credit),
                  debit == 0 || credit == 0 else { return nil }
            let signed = debit != 0 ? -abs(debit) : abs(credit)
            if let index = columns.type {
                let explicit = direction(record[safe: index] ?? "")
                if columns.explicitDirection && explicit == nil { return nil }
                if let explicit, signed != 0, explicit != (signed > 0) { return nil }
            }
            return signed
        }
        guard let amountIndex = columns.amount, let amount = parseAmount(record[safe: amountIndex] ?? "", fractionDigits: fractionDigits, decimalCommaPreferred: decimalCommaPreferred) else {
            return nil
        }
        if let typeIndex = columns.type {
            let type = (record[safe: typeIndex] ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let incoming = direction(type) {
                // A negative signed amount cannot also be a credit. Positive
                // magnitudes are normal for unsigned Amount + DR/CR exports.
                guard !incoming || amount >= 0 else { return nil }
                return incoming ? abs(amount) : -abs(amount)
            }
            if columns.explicitDirection { return nil }
            let tokens = Set(type.split { !$0.isLetter }.map(String.init))
            if ["dépense", "débit", "retrait", "шығыс"].contains(type)
                || ["expense", "debit", "spending", "расход"].contains(where: { type.contains($0) }) || tokens.contains("out") {
                return -abs(amount)
            }
            if ["revenu", "crédit", "dépôt", "кіріс"].contains(type)
                || ["income", "credit", "доход"].contains(where: { type.contains($0) }) || tokens.contains("in") {
                return amount >= 0 ? amount : nil
            }
        }
        return amount
    }

    // MARK: Amounts

    /// Minor units, signed. Handles "-12.50", "£-12.50", "12.50-" and "(12.50)"; a reference after the amount adds nothing.
    static func parseAmount(_ raw: String, fractionDigits: Int, decimalCommaPreferred: Bool = false) -> Int? {
        guard (0...9).contains(fractionDigits) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let number = number(in: trimmed) else { return nil }
        let kept = number.text
        // The sign sits beside the number: "-12.50", "£-12.50", "12.50-", "(12.50)".
        // A hyphen further on ("12.50 ref A-") is part of a reference, not a sign.
        let leading = number.before.trimmingCharacters(in: .whitespaces)
        let trailing = number.after.trimmingCharacters(in: .whitespaces)
        let isNegative = (leading.hasPrefix("(") && trailing.hasPrefix(")"))
            || leading.hasPrefix("-") || leading.hasPrefix("−")
            || leading.hasSuffix("-") || leading.hasSuffix("−")
            || trailing.hasPrefix("-") || trailing.hasPrefix("−")

        var wholePart = kept
        var fractionPart = ""
        let lastComma = kept.lastIndex(of: ",")
        let lastDot = kept.lastIndex(of: ".")
        let separator: String.Index?
        switch (lastComma, lastDot) {
        case let (comma?, dot?):
            separator = max(comma, dot)
        case let (comma?, nil):
            if kept.count(where: { $0 == "," }) > 1 {
                separator = nil
            } else {
                let prefixDigits = kept[..<comma].filter(\.isNumber)
                let tailCount = kept.distance(from: comma, to: kept.endIndex) - 1
                let isThousandsShape = tailCount == 3 && (1...3).contains(prefixDigits.count) && !prefixDigits.hasPrefix("0")
                if isThousandsShape {
                    if fractionDigits == 3 {
                        // In semicolon-delimited European CSVs, comma is the decimal separator ("1,234" -> 1.234).
                        // Without that table context, "1,500" in a 3-decimal currency is ambiguous and rejected.
                        if decimalCommaPreferred {
                            separator = comma
                        } else {
                            return nil
                        }
                    } else {
                        separator = nil
                    }
                } else {
                    separator = comma
                }
            }
        case let (nil, dot?):
            if kept.count(where: { $0 == "." }) > 1 {
                separator = nil
            } else {
                // Treat a single dot as a decimal separator so "0.500" and "12.345"
                // are never silently multiplied by 1000x as thousands grouping.
                separator = dot
            }
        case (nil, nil):
            separator = nil
        }
        if let separator {
            wholePart = String(kept[..<separator])
            fractionPart = String(kept[kept.index(after: separator)...])
        }
        let wholeDigits = wholePart.filter(\.isNumber)
        guard let whole = Int(wholeDigits.isEmpty ? "0" : wholeDigits) else { return nil }
        let fractionDigitsInFile = fractionPart.filter(\.isNumber)
        // A statement describes already-booked amounts, not values to round.
        // Trailing zeroes are harmless, but a nonzero discarded digit is not.
        guard fractionDigitsInFile.dropFirst(fractionDigits).allSatisfy({ $0 == "0" }) else { return nil }
        var fraction = String(fractionDigitsInFile.prefix(fractionDigits))
        while fraction.count < fractionDigits { fraction += "0" }
        var scale = 1
        for _ in 0..<fractionDigits { scale *= 10 }
        let (scaled, scaleOverflow) = whole.multipliedReportingOverflow(by: scale)
        guard !scaleOverflow, let fractionValue = Int(fraction.isEmpty ? "0" : fraction) else { return nil }
        let (minor, additionOverflow) = scaled.addingReportingOverflow(fractionValue)
        guard !additionOverflow else { return nil }
        return isNegative ? -minor : minor
    }

    /// The first number in the text, as digits, commas and dots. It ends where the
    /// number does, so a reference after it ("12.5 ref A-1") adds no digits.
    ///
    /// A comma or dot belongs to it between two digits, or before the first one
    /// (".50", but not "Rs.500"). A space does only where it groups thousands:
    /// "1 234,56" is one number, "12.50 123" is a number and something else.
    private static func number(in text: String) -> (text: String, before: String, after: String)? {
        let characters = Array(text)
        guard let first = characters.firstIndex(where: \.isNumber) else { return nil }
        func isDigit(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index].isNumber }

        var kept = ""
        var start = first
        if first > 0, ".,".contains(characters[first - 1]), first == 1 || !characters[first - 2].isLetter {
            kept.append(characters[first - 1])
            start = first - 1
        }
        /// Digits since the last space, while a space may still group them.
        var group: Int? = kept.isEmpty ? 0 : nil
        var index = first
        while index < characters.count {
            let character = characters[index]
            if character.isNumber {
                kept.append(character)
                group = group.map { $0 + 1 }
            } else if ".,".contains(character), isDigit(index + 1) {
                kept.append(character)
                group = nil
            } else if "'’".contains(character), isDigit(index + 1) {
                group = nil
            } else if character.isWhitespace, let digits = group, (1...3).contains(digits),
                      isDigit(index + 1), isDigit(index + 2), isDigit(index + 3), !isDigit(index + 4) {
                group = 0
            } else {
                break
            }
            index += 1
        }
        return (kept, String(characters[..<start]), String(characters[index...]))
    }

    // MARK: Dates

    static let dateFormats = [
        "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd", "yyyy/MM/dd",
        "dd/MM/yyyy HH:mm", "dd/MM/yyyy", "MM/dd/yyyy", "dd.MM.yyyy HH:mm", "dd.MM.yyyy", "dd-MM-yyyy", "d MMM yyyy",
    ]

    /// Uses whole-file evidence to select a format. If day/month order remains
    /// ambiguous, require explicit mapping instead of guessing from device locale.
    static func chooseDateFormat(for samples: [String]) -> String? {
        let trimmed = samples.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !trimmed.isEmpty else { return nil }

        // Slash dates have two supported day/month orders. Dot and hyphen
        // dates with a trailing year have only the explicit DMY format.
        let numeric = trimmed.filter {
            $0.range(of: #"^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}$"#, options: .regularExpression) != nil
        }
        if !numeric.isEmpty {
            var dmy = true, mdy = true, differs = false
            for raw in numeric {
                let parts = raw.split(separator: "/")
                guard parts.count == 3, let first = Int(parts[0]), let second = Int(parts[1]),
                      let year = Int(parts[2]) else { return nil }
                func valid(_ month: Int, _ day: Int) -> Bool {
                    StatementBookingEvidence.validDay(String(format: "%04d-%02d-%02d", year, month, day))
                }
                let a = valid(second, first), b = valid(first, second)
                if !a && !b { continue }
                dmy = dmy && a
                mdy = mdy && b
                differs = differs || first != second
            }
            if (dmy && mdy && differs) || (!dmy && !mdy) { return nil }
        }
        var bestFormat: String?
        var bestCount = 0
        for format in dateFormats {
            let formatter = makeFormatter(format)
            let matches = trimmed.count { formatter.date(from: $0) != nil }
            if matches == trimmed.count { return format }
            if matches > bestCount {
                bestCount = matches
                bestFormat = format
            }
        }
        return bestCount > 0 ? bestFormat : nil
    }

    /// Fixed formats for reading files, so en_US_POSIX on purpose.
    static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }

    // MARK: Fields

    static func detectDelimiter(_ header: String) -> Character {
        // During delimiter discovery, any candidate separator can mark a
        // field boundary. This lets a quoted comma-containing label in a
        // semicolon file stay quoted even before the delimiter is known.
        let candidates: [Character] = [",", ";", "\t"]
        var counts: [Character: Int] = [:]
        var quoted = false
        var fieldStart = true
        var index = header.startIndex
        while index < header.endIndex {
            let character = header[index]
            if character == "\"" {
                if quoted {
                    let next = header.index(after: index)
                    if next < header.endIndex, header[next] == "\"" {
                        index = header.index(after: next)
                        continue
                    }
                    quoted = false
                    fieldStart = false
                } else if fieldStart {
                    quoted = true
                }
            } else if !quoted {
                if candidates.contains(character) {
                    counts[character, default: 0] += 1
                    fieldStart = true
                } else if !character.isWhitespace {
                    fieldStart = false
                }
            }
            index = header.index(after: index)
        }
        var best: Character = ","
        for delimiter in candidates where counts[delimiter, default: 0] > counts[best, default: 0] {
            best = delimiter
        }
        return best
    }

    /// Detect obvious headerless transaction rows without guessing a schema
    /// or consuming the first real transaction as a column label.
    private static func looksLikeDataRow(_ fields: [String]) -> Bool {
        let trimmed = fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let dateFields = trimmed.indices.filter {
            trimmed[$0].range(of: #"^\d{1,4}[-/.]\d{1,2}[-/.]\d{1,4}(?:[ T].*)?$"#, options: .regularExpression) != nil
        }
        guard !dateFields.isEmpty else { return false }
        return trimmed.indices.contains { index in
            !dateFields.contains(index) &&
                trimmed[index].range(of: #"^[+−-]?[\s\p{Sc}]*[0-9]+(?:[.,\s][0-9]+)*[\s\p{Sc}]*$"#,
                                     options: .regularExpression) != nil
        }
    }

    private struct TableStart {
        let text: String
        let header: String
        let delimiter: Character
        let ambiguous: Bool
    }

    /// A bounded preamble scan shared by inspection and parsing. Never change
    /// a recognized first header, and never infer financial column semantics
    /// from data alone. Provider signatures keep their dedicated strict parser.
    private static func tableStart(in text: String) -> TableStart {
        let prefix = text.prefix(65_536)
        let lines = prefix.split(maxSplits: 64, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .prefix(64)
        let nonempty = lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let first = nonempty.first else {
            return TableStart(text: text, header: "", delimiter: ",", ambiguous: false)
        }
        func table(_ line: Substring, ambiguous: Bool = false) -> TableStart {
            let header = String(line)
            return TableStart(text: String(text[line.startIndex...]), header: header,
                              delimiter: detectDelimiter(header), ambiguous: ambiguous)
        }
        func recognized(_ line: Substring) -> Bool {
            let header = String(line)
            if bankHeader(in: header) != nil { return true }
            let labels = fields(of: header, delimiter: detectDelimiter(header)).map {
                $0.lowercased().trimmingCharacters(in: .whitespaces)
            }
            let columns = Columns(header: labels)
            return columns.hasRecognizedDate && (columns.amount != nil || columns.debit != nil || columns.credit != nil)
        }
        // Treat a recognizable first header as authoritative even when its
        // monetary mapping or date order is ambiguous.
        if recognized(first) || looksLikeDataRow(fields(of: String(first), delimiter: detectDelimiter(String(first)))) {
            return table(first)
        }

        // Do not search inside a possibly multiline quoted first record.
        // Also keep arbitrary unknown headers available for explicit mapping.
        var candidates: [Substring] = []
        for line in nonempty.dropFirst() {
            let prior = text[first.startIndex..<line.startIndex]
            if prior.contains("\"") { break }
            guard recognized(line) else { continue }
            // A complete provider signature must never fall back to a generic
            // parser; partial signatures are equally important to detect.
            if bankHeader(in: String(line)) != nil {
                candidates.append(line)
                continue
            }
            let header = String(line)
            let delimiter = detectDelimiter(header)
            let labels = fields(of: header, delimiter: delimiter)
            let columns = Columns(header: labels.map { $0.lowercased().trimmingCharacters(in: .whitespaces) })
            // Corroborate the table shape with a following record, without
            // guessing ambiguous dates or directions during header discovery.
            let next = nonempty.first { $0.startIndex >= line.endIndex }
            guard let next, fields(of: String(next), delimiter: delimiter).count == labels.count,
                  columns.hasRecognizedDate else { continue }
            candidates.append(line)
        }
        if candidates.count == 1, let candidate = candidates.first { return table(candidate) }
        return table(first, ambiguous: candidates.count > 1)
    }

    /// Splits the file into records. A line break inside a quoted field stays in the
    /// field, so a note our own export wrote over two lines comes back whole. A quote
    /// only opens a field at its start; a stray one mid-field ("5\" screen") is text.
    static func splitRecords(in text: String, delimiter: Character) -> [String] {
        scanRecords(in: text, delimiter: delimiter).records
    }

    private static func scanRecords(in text: String, delimiter: Character, honorCancellation: Bool = false) -> (records: [String], complete: Bool) {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var index = text.startIndex
        var scanned = 0
        while index < text.endIndex {
            if honorCancellation, (scanned & 1023) == 0, Task.isCancelled { return ([], false) }
            scanned &+= 1
            let character = text[index]
            if inQuotes {
                current.append(character)
                if character == "\"" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\"" {
                        current.append("\"")
                        index = next
                    } else {
                        inQuotes = false
                    }
                }
            } else if character == "\"" {
                let previous = current.last { !$0.isWhitespace || $0 == delimiter }
                if previous == nil || previous == delimiter { inQuotes = true }
                current.append(character)
            } else if character.isNewline {
                result.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index = text.index(after: index)
        }
        result.append(current)
        return (result, !inQuotes && (!honorCancellation || !Task.isCancelled))
    }

    /// Splits one line, honouring double quotes ("Coffee, large" stays one field).
    static func fields(of line: String, delimiter: Character) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = line.makeIterator()
        while let character = iterator.next() {
            if character == "\"" {
                if inQuotes, let next = iterator.next() {
                    if next == "\"" {
                        current.append("\"")
                    } else {
                        inQuotes = false
                        if next == delimiter {
                            result.append(current)
                            current = ""
                        } else {
                            current.append(next)
                        }
                    }
                } else if inQuotes {
                    // Closing quote at the end of the line.
                    inQuotes = false
                } else if current.trimmingCharacters(in: .whitespaces).isEmpty {
                    inQuotes = true
                } else {
                    // A quote mid-field ("5\" screen") is part of the text.
                    current.append(character)
                }
            } else if character == delimiter, !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
