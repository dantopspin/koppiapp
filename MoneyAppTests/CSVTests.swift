import Foundation
import Testing
@testable import MoneyApp

struct CSVImporterTests {
    @Test func cancelledGenericImportDoesNotReturnPartialRows() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try CSVImporter.parse("Date,Amount\n2026-12-01,-1", fractionDigits: 2)
                return false
            } catch {
                return true
            }
        }
        #expect(await task.value)
    }

    @Test func manualMappingMustRetainExplicitDirection() throws {
        let csv = "Date;Amount;DR/CR;Description\n2026-12-01;100;DR;Groceries"
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(csv, fractionDigits: 2, mapping: .init(date: 0, amount: 1, note: 3))
        }
        let result = try CSVImporter.parse(csv, fractionDigits: 2, mapping: .init(date: 0, amount: 1, note: 3, type: 2))
        #expect(result.rows.count == 1)
        #expect(result.rows.first?.isMoneyIn == false)
    }

    @Test func incompleteGenericQuotedRecordFailsClosed() {
        let csv = "Date,Amount,Description\n2026-12-01,-100,Groceries\n2026-12-02,-20,\"unfinished"
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(csv, fractionDigits: 2)
        }
    }

    @Test func completeMultilineQuotedRecordStillImports() throws {
        let csv = "Date,Amount,Description\n2026-12-01,-100,\"Groceries\nand \"\"coffee\"\"\""
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 1)
        #expect(result.rows.first?.note == "Groceries\nand \"coffee\"")
    }

    @Test("Monzo-style: signed amount, comma delimiter, ISO dates")
    func signedAmounts() throws {
        let csv = """
        Date,Name,Category,Amount
        2026-11-01,Pret A Manger,Eating out,-4.50
        2026-11-02,Salary,Income,2100.00
        2026-11-03,"Tesco, Express",Groceries,-12.30
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 3)
        #expect(result.skippedLines == 0)
        #expect(result.rows[0].minorUnits == 450)
        #expect(!result.rows[0].isMoneyIn)
        #expect(result.rows[0].category == .eatingOut)
        #expect(result.rows[1].isMoneyIn)
        #expect(result.rows[1].category == .income)
        #expect(result.rows[2].note == "Tesco, Express")
        #expect(result.rows[2].category == .groceries)
    }

    @Test("Bank-style: semicolons, paid out / paid in columns, dd.MM.yyyy, comma decimals")
    func debitCredit() throws {
        let csv = """
        Дата;Описание;Списание;Зачисление
        05.11.2026;Magnum;1 250,50;
        06.11.2026;Зарплата;;350 000,00
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 2)
        #expect(result.rows[0].minorUnits == 125_050)
        #expect(!result.rows[0].isMoneyIn)
        #expect(result.rows[1].minorUnits == 35_000_000)
        #expect(result.rows[1].isMoneyIn)
    }

    @Test("US dates are decided by the whole file")
    func usDates() throws {
        let csv = """
        Date,Description,Amount
        11/03/2026,Coffee,-3.00
        11/28/2026,Lunch,-12.00
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        let calendar = Calendar(identifier: .gregorian)
        #expect(calendar.component(.month, from: result.rows[0].date) == 11)
        #expect(calendar.component(.day, from: result.rows[0].date) == 3)
    }

    @Test("Type column flips the sign of positive amounts")
    func typeColumn() throws {
        let csv = """
        date,type,amount,note
        2026-11-01,expense,9.99,Netflix
        2026-11-02,income,50,Refund
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(!result.rows[0].isMoneyIn)
        #expect(result.rows[1].isMoneyIn)
    }

    @Test("Unreadable lines are counted, not fatal")
    func skipsBadLines() throws {
        let csv = """
        Date,Amount,Description
        2026-11-01,-5.00,Coffee
        2026-11-02,,Nothing
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 1)
        #expect(result.skippedLines == 1)
    }

    @Test("Missing columns give a clear error")
    func errors() {
        #expect(throws: CSVImporter.ImportError.noDateColumn) {
            try CSVImporter.parse("Name,Amount\nCoffee,1\n", fractionDigits: 2)
        }
        #expect(throws: CSVImporter.ImportError.noAmountColumn) {
            try CSVImporter.parse("Date,Name\n2026-11-01,Coffee\n", fractionDigits: 2)
        }
        #expect(throws: CSVImporter.ImportError.empty) {
            try CSVImporter.parse("Date,Amount\n", fractionDigits: 2)
        }
    }

    @Test("Amount formats", arguments: [
        ("£1,234.56", 2, 123_456),
        ("1 234,56 ₸", 2, 123_456),
        ("1.234,56", 2, 123_456),
        ("-12.5", 2, -1_250),
        ("(7.00)", 2, -700),
        ("1,500", 2, 150_000),
        ("12,50", 2, 1_250),
        ("1500", 0, 1_500),
        ("1.234", 3, 1_234),
    ])
    func amounts(raw: String, digits: Int, expected: Int) {
        #expect(CSVImporter.parseAmount(raw, fractionDigits: digits) == expected)
    }

    @Test("Amounts outside integer storage are rejected instead of trapping")
    func rejectsOverflow() throws {
        #expect(CSVImporter.parseAmount(String(Int.max), fractionDigits: 2) == nil)
        #expect(CSVImporter.parseAmount("92233720368547758.08", fractionDigits: 2) == nil)
        #expect(CSVImporter.parseAmount("10", fractionDigits: -1) == nil)
        #expect(CSVImporter.parseAmount("10", fractionDigits: 100) == nil)
        let csv = "Date,Amount\n2026-11-01,9223372036854775807\n2026-11-02,-2.50"
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.skippedLines == 1)
        #expect(result.rows.map(\.minorUnits) == [250])
    }

    @Test("UTF-8 BOM does not hide a quoted date header")
    func byteOrderMark() throws {
        let csv = "\u{FEFF}\"Date\",Amount\n2026-11-01,-2.50"
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 1)
    }

    @Test("Explicit currencies preserve minor units and transfers are not income")
    func currencyAndTransfers() throws {
        let csv = """
        Date,Amount,Currency,Type,Description
        2026-11-01,-1200,JPY,expense,Ramen
        2026-11-02,-1.234,KWD,expense,Coffee
        2026-11-03,50,GBP,move,Transfer
        2026-11-04,25,GBP,income,Refund
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.skippedLines == 1)
        #expect(result.rows.map(\.minorUnits) == [1200, 1234, 2500])
        #expect(result.rows.map(\.currencyCode) == ["JPY", "KWD", "GBP"])
        #expect(result.rows.last?.isMoneyIn == true)
    }

    @Test("International header aliases retain explicit currency and direction")
    func internationalHeaders() throws {
        // Synthetic fixtures, not a claim of compatibility with named banks.
        let french = """
        Date de transaction;Libellé;Débit (CAD);Crédit (CAD);Devise
        2026-11-01;Café;12,50;;CAD
        2026-11-02;Salaire;;100,00;CAD
        """
        let kazakh = """
        Операция күні;Сипаттама;Шығыс (KZT);Кіріс (KZT);Валюта
        2026-11-01;Дүкен;1 250,50;;KZT
        2026-11-02;Түсім;;2 000,00;KZT
        """
        for (csv, code, amounts) in [(french, "CAD", [1250, 10000]), (kazakh, "KZT", [125050, 200000])] {
            let result = try CSVImporter.parse(csv, fractionDigits: 2)
            #expect(result.skippedLines == 0)
            #expect(result.rows.map(\.minorUnits) == amounts)
            #expect(result.rows.map(\.isMoneyIn) == [false, true])
            #expect(result.rows.allSatisfy { $0.currencyCode == code && !$0.note.isEmpty })
        }
    }

    @Test("Normalized column labels and localized transfers stay conservative")
    func normalizedInternationalHeaders() throws {
        let csv = """
        Transaction_Date;Transaction_Description;Amount;Currency_Code;Transaction_Type
        2026-11-01;Coffee;12.50;USD;expense
        2026-11-02;Salaire;100;CAD;revenu
        2026-11-03;Between accounts;50;CAD;virement interne
        2026-11-04;Аударым;500;KZT;ішкі аударым
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.skippedLines == 2)
        #expect(result.rows.map(\.note) == ["Coffee", "Salaire"])
        #expect(result.rows.map(\.isMoneyIn) == [false, true])
        #expect(result.rows.map(\.currencyCode) == ["USD", "CAD"])
    }

    @Test("Explicit column mapping recovers unknown headers and ambiguous date order")
    func explicitMapping() throws {
        let csv = """
        When;Local value (CAD);Details here;Account currency
        03/04/2026;-12,50;Coffee;CAD
        """
        let inspection = try #require(CSVImporter.inspect(csv))
        #expect(inspection.headers == ["When", "Local value (CAD)", "Details here", "Account currency"])
        #expect(throws: CSVImporter.ImportError.noDateColumn) {
            try CSVImporter.parse(csv, fractionDigits: 2)
        }
        let mapping = CSVImporter.Mapping(date: 0, amount: 1, note: 2, currency: 3, dateFormat: "MM/dd/yyyy")
        let result = try CSVImporter.parse(csv, fractionDigits: 0, mapping: mapping)
        let row = try #require(result.rows.first)
        #expect(result.skippedLines == 0)
        #expect(row.minorUnits == 1250)
        #expect(!row.isMoneyIn)
        #expect(row.currencyCode == "CAD")
        #expect(row.note == "Coffee")
        #expect(Calendar.current.component(.month, from: row.date) == 3)
        #expect(Calendar.current.component(.day, from: row.date) == 4)
    }

    @Test("Invalid and conflicting explicit monetary mappings fail closed")
    func invalidMappings() throws {
        let csv = "When;Out (USD);In (EUR);Memo\n2026-11-01;12;;Coffee"
        let invalid: [CSVImporter.Mapping] = [
            .init(date: 0, amount: 0),
            .init(date: 0, amount: 5),
            .init(date: 0, amount: 1, credit: 2),
            .init(date: 0, debit: 1, credit: 2),
            .init(date: 0, amount: 1, dateFormat: "unknown")
        ]
        for mapping in invalid {
            #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
                try CSVImporter.parse(csv, fractionDigits: 2, mapping: mapping)
            }
        }
        let valid = CSVImporter.Mapping(date: 0, debit: 1, note: 3)
        let result = try CSVImporter.parse(csv, fractionDigits: 2, mapping: valid)
        #expect(result.rows.first?.minorUnits == 1200)
        #expect(result.rows.first?.currencyCode == "USD")
        #expect(result.rows.first?.isMoneyIn == false)
    }

    @Test("Quoted fields keep commas and escaped quotes")
    func quotedFields() {
        #expect(CSVImporter.fields(of: #"a,"b, c","say ""hi""",d"#, delimiter: ",") == ["a", "b, c", #"say "hi""#, "d"])
    }
}

@MainActor
struct CSVImportOccurrencesTests {
    @Test("Statement occurrences are matched one for one")
    func occurrences() throws {
        let store = MoneyStore.sample()
        let card = try #require(store.defaultCard)
        // Real parsed occurrences have independent row UUIDs even when their
        // financial signatures are identical. Reusing one row UUID is a
        // malformed batch, covered by StatementProvenanceTests.
        func rows(_ count: Int) -> [ImportedRow] {
            (0..<count).map { _ in
                ImportedRow(date: store.now, minorUnits: 123, isMoneyIn: false, note: "Occurrence fixture", category: .other)
            }
        }
        store.payments = []
        #expect(store.newImportRows(rows(2), currencyCode: card.currencyCode, cardID: card.id).count == 2)
        #expect(store.importPayments(rows(1), into: card.id) == 1)
        #expect(store.newImportRows(rows(2), currencyCode: card.currencyCode, cardID: card.id).count == 1)
        #expect(store.importPayments(rows(2), into: card.id) == 1)
        #expect(store.importPayments(rows(2), into: card.id) == 0)
        #expect(store.importPayments(rows(3), into: card.id) == 1)
        #expect(store.payments.count == 3)
    }
}

struct CSVExporterTests {
    @Test("Spreadsheet-safe text is reversible only for marked Koppi exports")
    func safeText() throws {
        let card = Card(name: "=Card", currencyCode: "GBP", tint: .violet, openingBalance: 0)
        let notes = ["=1+1", "+SUM(A1)", "-text", "@name", "\tformula", "\rformula", "O\u{27}Brien", "\u{27}=literal", "line\rbreak"]
        let payments = notes.map { Payment(amount: Money(minorUnits: 450, currencyCode: "GBP"), category: .other, cardID: card.id, note: $0, date: .now) }
        let csv = CSVExporter.csv(payments: payments, cards: [card])
        #expect(csv.hasPrefix("\u{FEFF}"))
        #expect(csv.contains("\r\n"))
        #expect(csv.contains(",-4.50,"))
        #expect(!csv.contains(",=1+1,"))
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(Set(result.rows.map(\.note)) == Set(notes))
        let bank = try CSVImporter.parse("Date,Amount,Note\n2026-11-01,-1,\u{27}=literal", fractionDigits: 2)
        #expect(bank.rows.first?.note == "\u{27}=literal")
    }

    @Test("UTF-16 and Windows-1251 statements decode")
    func encodings() throws {
        let text = "Дата;Сумма\n01.11.2026;-4 500,00"
        for encoding in [String.Encoding.utf16, .windowsCP1251] {
            let data = try #require(text.data(using: encoding))
            let decoded = try #require(CSVImporter.decode(data))
            #expect(try CSVImporter.parse(decoded, fractionDigits: 2).rows.first?.minorUnits == 450_000)
        }
    }

    @Test("Explicit Unicode BOMs preserve multilingual statement data")
    func explicitUnicodeByteOrders() throws {
        let text = "Date;Amount;Description\r\n2026-11-01;-4,50;Дүкен 星巴克 ☕️\n"
        let formats: [([UInt8], String.Encoding)] = [
            ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
            ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian),
            ([0xEF, 0xBB, 0xBF], .utf8),
            ([0xFF, 0xFE], .utf16LittleEndian),
            ([0xFE, 0xFF], .utf16BigEndian)
        ]
        for (mark, encoding) in formats {
            let payload = try #require(text.data(using: encoding))
            let data = Data(mark) + payload
            let decoded = try #require(CSVImporter.decode(data))
            #expect(decoded == text)
            #expect(try StatementFileFormat.detect(extension: "txt", data: data) == .csv)
            let parsed = try CSVImporter.parse(decoded, fractionDigits: 2)
            #expect(parsed.rows.count == 1)
            let row = try #require(parsed.rows.first)
            #expect(row.minorUnits == 450)
            #expect(!row.isMoneyIn)
            #expect(row.note == "Дүкен 星巴克 ☕️")
        }
        #expect(CSVImporter.decode(Data(text.utf8)) == text)
    }

    @Test("Malformed explicitly encoded documents never fall back to legacy decoding")
    func malformedUnicodeByteOrders() {
        let invalid: [[UInt8]] = [
            [0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00], // truncated UTF-32 LE
            [0x00, 0x00, 0xFE, 0xFF, 0x00, 0x11, 0x00, 0x00], // out-of-range scalar
            [0xFF, 0xFE, 0x00, 0x00, 0x00, 0xD8, 0x00, 0x00], // surrogate scalar
            [0xFF, 0xFE, 0x00, 0xD8], // unpaired UTF-16 surrogate
            [0xEF, 0xBB, 0xBF, 0xC0, 0xAF], // invalid UTF-8
            [0xEF, 0xBB, 0xBF, 0x00], // embedded NUL
            [0xFE, 0xFF, 0x00, 0x41, 0x00], // truncated UTF-16 BE
            [0xFF, 0xFE, 0x00, 0x00] // BOM only
        ]
        for bytes in invalid {
            #expect(CSVImporter.decode(Data(bytes)) == nil)
            #expect(throws: StructuredStatementImporter.ImportError.self) {
                try StatementFileFormat.detect(extension: "txt", data: Data(bytes))
            }
        }
    }

    @Test("Export reads back through the importer")
    func roundTrip() throws {
        let card = Card(name: "Everyday", currencyCode: "GBP", tint: .violet, openingBalance: 0)
        let date = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 9)))
        let payments = [
            Payment(amount: Money(minorUnits: 450, currencyCode: "GBP"), category: .eatingOut, cardID: card.id, note: "Coffee, oat milk", date: date),
            Payment(kind: .moneyIn, amount: Money(minorUnits: 210_000, currencyCode: "GBP"), category: .income, cardID: card.id, note: "Pay", date: date),
        ]
        let csv = CSVExporter.csv(payments: payments, cards: [card])
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.count == 2)
        #expect(result.rows.map(\.minorUnits).sorted() == [450, 210_000])
        #expect(result.rows.contains { $0.note == "Coffee, oat milk" && !$0.isMoneyIn })
        #expect(result.rows.contains { $0.note == "Pay" && $0.isMoneyIn })
    }

    @Test("Plain amounts keep each currency's decimals", arguments: [
        (Money(minorUnits: 5, currencyCode: "GBP"), "0.05"),
        (Money(minorUnits: 123_456, currencyCode: "GBP"), "1234.56"),
        (Money(minorUnits: 1_500, currencyCode: "JPY"), "1500"),
        (Money(minorUnits: 1_234, currencyCode: "KWD"), "1.234"),
    ])
    func plain(money: Money, expected: String) {
        #expect(CSVExporter.plain(money) == expected)
    }
}


extension CSVImporterTests {
    private var alipayHeader: String {
        "交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注,"
    }

    private var wechatHeader: String {
        "交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注"
    }

    @Test func alipayWalletProfileReadsOnlyCompletedWalletPurchases() throws {
        let csv = """
        支付宝交易明细
        账户: synthetic
        \(alipayHeader)
        2026-11-03 00:01:02,餐饮美食,测试咖啡,private-account,饮品,支出,12.50,余额,交易成功,order-1,merchant-1,,
        2026-11-03 12:00:00,餐饮美食,测试餐厅,private-account,餐费,支出,30.00,银行卡,交易成功,order-2,merchant-2,,
        2026-11-04 12:00:00,退款,测试餐厅,private-account,退款,收入,30.00,余额,退款成功,order-3,merchant-3,,
        2026-11-05 12:00:00,转账红包,测试,private-account,转账,支出,10.00,余额,交易成功,order-4,merchant-4,,
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 0)
        #expect(result.walletProvider == .alipay)
        #expect(result.rows.count == 1)
        #expect(result.skippedLines == 3)
        let row = try #require(result.rows.first)
        #expect(row.currencyCode == "CNY")
        #expect(row.minorUnits == 1250)
        #expect(!row.isMoneyIn)
        #expect(row.note == "测试咖啡")
        #expect(row.statementProvenance?.identity == nil)
        #expect(CSVImporter.makeFormatter("yyyy-MM-dd").string(from: row.date) == "2026-11-03")
        #expect(CSVImporter.inspect(csv) == nil)
    }

    @Test func wechatWalletProfileExcludesUncertainMovementsAndCurrency() throws {
        let csv = """
        微信支付交易明细
        \(wechatHeader)
        2026-11-03 10:00:00,商户消费,"测试,商户",商品,支出,¥12.50,零钱,支付成功,w-1,m-1,
        2026-11-04 10:00:00,二维码收款,测试顾客,商品,收入,￥5,零钱,已收款,w-2,m-2,
        2026-11-05 10:00:00,零钱提现,测试,提现,支出,¥20.00,零钱,支付成功,w-3,m-3,
        2026-11-06 10:00:00,商户消费,测试,商品,支出,¥1.001,零钱,支付成功,w-4,m-4,
        2026-11-07 10:00:00,商户消费,测试,商品,支出,USD 1.00,零钱,支付成功,w-5,m-5,
        2026-11-08 10:00:00,商户消费,测试,商品,支出,1.00,零钱,处理中,w-6,m-6,
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 3)
        #expect(result.walletProvider == .wechat)
        #expect(result.rows.map(\.minorUnits) == [1250, 500])
        #expect(result.rows.map(\.isMoneyIn) == [false, true])
        #expect(result.rows.allSatisfy { $0.currencyCode == "CNY" })
        #expect(result.rows.first?.note == "测试,商户")
        #expect(result.skippedLines == 4)
    }

    @Test func providerDuplicateReferencesAndMalformedQuotesFailClosed() {
        let row = "2026-11-03 10:00:00,商户消费,测试,商品,支出,12.50,零钱,支付成功,w-1,m-1,"
        #expect(throws: CSVImporter.ImportError.unsafeWalletStatement) {
            try CSVImporter.parse(wechatHeader + "\n" + row + "\n" + row, fractionDigits: 2)
        }
        #expect(throws: CSVImporter.ImportError.unsafeWalletStatement) {
            try CSVImporter.parse(wechatHeader + "\n" + row + "\"unfinished", fractionDigits: 2)
        }
        let incomplete = wechatHeader.replacingOccurrences(of: ",金额(元)", with: "")
        #expect(throws: CSVImporter.ImportError.unsafeWalletStatement) {
            try CSVImporter.parse(incomplete + "\n" + row, fractionDigits: 2)
        }
    }

    @Test func providerAmountOverflowAndImpossibleDateAreExcluded() throws {
        let csv = """
        \(wechatHeader)
        2026-02-30 10:00:00,商户消费,测试,商品,支出,12.50,零钱,支付成功,w-1,m-1,
        2026-11-03 24:00:00,商户消费,测试,商品,支出,12.50,零钱,支付成功,w-2,m-2,
        2026-11-03 10:00:00,商户消费,测试,商品,支出,92233720368547758.08,零钱,支付成功,w-3,m-3,
        2026-11-03 10:00:00,商户消费,测试,商品,支出,1.00,零钱,支付成功,w-4,m-4,
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.map(\.minorUnits) == [100])
        #expect(result.skippedLines == 3)
    }

    @Test func walletProfileCannotBeOverriddenWithGenericColumnMapping() {
        let row = "2026-11-03 10:00:00,商户消费,测试,商品,支出,12.50,零钱,支付成功,w-1,m-1,"
        let mapping = CSVImporter.Mapping(date: 0, amount: 5)
        #expect(throws: CSVImporter.ImportError.unsafeWalletStatement) {
            try CSVImporter.parse(wechatHeader + "\n" + row, fractionDigits: 2, mapping: mapping)
        }
    }

    @Test func genericCSVRetainsExistingBehavior() throws {
        let result = try CSVImporter.parse("Date,Description,Amount\n2026-11-03,Alipay reference,-3.50", fractionDigits: 2)
        #expect(result.walletProvider == nil)
        #expect(result.rows.map(\.minorUnits) == [350])
    }
}


extension CSVImporterTests {
    @Test func revolutProfileUsesCompletedDateAndRejectsUncertainMovements() throws {
        let csv = """
        Type,Product,Started Date,Completed Date,Description,Amount,Fee,Currency,State,Balance
        CARD_PAYMENT,Current,2026-11-01 23:59:00,2026-11-03 08:00:00,Coffee,-4.50,0.00,GBP,COMPLETED,95.50
        CARD_PAYMENT,Current,2026-11-03 09:00:00,,Pending,-2.00,0.00,GBP,PENDING,
        TOPUP,Current,2026-11-03 09:00:00,2026-11-03 09:00:00,Top up,50,0,GBP,COMPLETED,145.50
        CARD_PAYMENT,Current,2026-11-03 09:00:00,2026-11-03 09:00:00,Fee purchase,-2,0.10,GBP,COMPLETED,143.40
        CARD_REFUND,Current,2026-11-04 09:00:00,2026-11-04 09:00:00,Refund,1.50,0,GBP,COMPLETED,144.90
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 0)
        #expect(result.bankProvider == .revolut)
        #expect(result.rows.map(\.minorUnits) == [450, 150])
        #expect(result.rows.map(\.isMoneyIn) == [false, true])
        #expect(result.skippedLines == 3)
        #expect(result.rows.first?.statementProvenance?.booking?.bookingDay == "2026-11-03")
        #expect(result.rows.first?.statementProvenance?.booking?.transactionDay == "2026-11-01")
        #expect(CSVImporter.inspect(csv) == nil)
    }

    @Test func n26ProfileUsesBookedEurosAndPreservesOriginalCurrency() throws {
        let csv = """
        Booking Date,Value Date,Partner Name,Partner Iban,Type,Payment Reference,Account Name,Amount (EUR),Original Amount,Original Currency,Exchange Rate
        2026-11-03,2026-11-02,Shop,private-iban,Mastercard Payment,private-reference,Main,-4.50,-800,JPY,0.005625
        2026-11-04,2026-11-04,Transfer,,Space transfer,,Main,-10,,, 
        """
        let result = try CSVImporter.parse(csv, fractionDigits: 0)
        #expect(result.bankProvider == .n26)
        #expect(result.skippedLines == 1)
        let row = try #require(result.rows.first)
        #expect(row.note == "Shop")
        #expect(row.currencyCode == "EUR")
        #expect(row.minorUnits == 450)
        #expect(row.statementProvenance?.identity == nil)
        #expect(row.statementProvenance?.booking?.originalAmount == Money(minorUnits: 800, currencyCode: "JPY"))
        #expect(row.statementProvenance?.booking?.valueDay == "2026-11-02")
        #expect(CSVImporter.inspect(csv) == nil)
    }

    @Test func providerPartialHeadersAndMixedCurrenciesCannotFallThrough() throws {
        let partial = "Type,Product,Started Date,Completed Date,Amount,State\nCARD_PAYMENT,Current,2026-11-01,2026-11-02,-5,COMPLETED"
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) { try CSVImporter.parse(partial, fractionDigits: 2) }
        #expect(CSVImporter.inspect(partial) == nil)
        let mixed = """
        Type,Product,Started Date,Completed Date,Description,Amount,Fee,Currency,State,Balance
        CARD_PAYMENT,Current,2026-11-01 09:00:00,2026-11-01 10:00:00,Shop,-1,0,GBP,COMPLETED,10
        CARD_PAYMENT,Current,2026-11-01 09:00:00,2026-11-01 10:00:00,Shop,-1,0,EUR,COMPLETED,10
        """
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) { try CSVImporter.parse(mixed, fractionDigits: 2) }
    }

    @Test func localizedHeadersAndMultipleDateColumnsRequireExplicitSelection() throws {
        let csv = "Buchungstag;Verwendungszweck;Betrag;Währung\n2026-11-01;Café;-4,50;EUR"
        let result = try CSVImporter.parse(csv, fractionDigits: 0)
        #expect(result.rows.first?.minorUnits == 450)
        #expect(result.rows.first?.currencyCode == "EUR")
        let dates = "Booking Date,Transaction Date,Amount\n2026-11-02,2026-11-01,-5"
        #expect(throws: CSVImporter.ImportError.noDateColumn) { try CSVImporter.parse(dates, fractionDigits: 2) }
        let mapped = try CSVImporter.parse(dates, fractionDigits: 2, mapping: .init(date: 0, amount: 2))
        #expect(mapped.rows.first?.minorUnits == 500)
    }
}


extension CSVImporterTests {
    @Test func ambiguousGenericDateOrderRequiresMapping() throws {
        let csv = "Date,Description,Amount\n03/04/2026,Coffee,-4.50\n05/06/2026,Lunch,-12.00"
        #expect(throws: CSVImporter.ImportError.unreadableDates) { try CSVImporter.parse(csv, fractionDigits: 2) }
        let parsed = try CSVImporter.parse(csv, fractionDigits: 2, mapping: .init(date: 0, amount: 2, note: 1, dateFormat: "dd/MM/yyyy"))
        #expect(parsed.rows.count == 2)
        #expect(CSVImporter.makeFormatter("yyyy-MM-dd").string(from: parsed.rows[0].date) == "2026-04-03")
    }

    @Test func missingProviderDateAndLocalizedUnsupportedProfilesCannotUseGenericMapping() {
        let inputs = [
            "Type,Product,Started Date,Description,Amount,Fee,Currency,State,Balance\nCARD_PAYMENT,Current,2026-11-01,Shop,-1,0,GBP,COMPLETED,10",
            "Datum,Empfänger,Kontonummer,Transaktionstyp,Verwendungszweck,Betrag (EUR),Betrag (Fremdwährung),Fremdwährung,Wechselkurs\n2026-11-01,Shop,,Card,,1,,,"
        ]
        for input in inputs {
            #expect(CSVImporter.inspect(input) == nil)
            #expect(throws: CSVImporter.ImportError.ambiguousAmounts) { try CSVImporter.parse(input, fractionDigits: 2) }
        }
    }

    @Test func genericMismatchedFieldCountsAndLocalizedTransfersAreExcluded() throws {
        let csv = "Datum;Betrag;Währung;Type\n2026-11-01;-4,50;EUR;expense\n2026-11-02;500;EUR;Umbuchung\n2026-11-03;-4;EUR;expense;unexpected"
        let result = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(result.rows.map(\.minorUnits) == [450])
        #expect(result.skippedLines == 2)
    }
}


extension CSVImporterTests {
    @Test func genericPreambleAndQuotedDelimitersShareInspectionAndParse() throws {
        let input = """
        Account statement
        Generated on 2026-11-30
        Date;Amount;"Description, merchant, details, memo";Currency
        2026-11-01;-4,50;Coffee;EUR
        2026-11-02;20,00;Refund;EUR
        """
        let inspected = try #require(CSVImporter.inspect(input))
        #expect(inspected.headers.count == 4)
        #expect(inspected.suggested.date == 0)
        #expect(inspected.suggested.amount == 1)
        let result = try CSVImporter.parse(input, fractionDigits: 2)
        #expect(result.rows.map(\.minorUnits) == [450, 2000])
        #expect(result.rows.map(\.isMoneyIn) == [false, true])
        #expect(result.skippedLines == 0)
        let mapped = try CSVImporter.parse(input, fractionDigits: 2,
                                            mapping: .init(date: 0, amount: 1, note: 2, currency: 3))
        #expect(mapped.rows.map(\.minorUnits) == [450, 2000])
    }

    @Test func preambleCannotBypassProviderValidation() throws {
        let input = """
        Account statement
        Type,Product,Started Date,Completed Date,Amount,State
        CARD_PAYMENT,Current,2026-11-01,2026-11-02,-5,COMPLETED
        """
        #expect(CSVImporter.inspect(input) == nil)
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(input, fractionDigits: 2)
        }
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(input, fractionDigits: 2, mapping: .init(date: 2, amount: 4))
        }
    }

    @Test func ambiguousPreambleTablesDoNotSilentlySelectOne() {
        let input = """
        Account statement
        Date,Amount,Description
        2026-11-01,-5,Coffee
        Date;Amount;Description
        2026-11-02;-10;Lunch
        """
        #expect(CSVImporter.inspect(input) == nil)
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(input, fractionDigits: 2)
        }
    }
}


extension CSVImporterTests {
    @Test func explicitDebitCreditDirectionNormalizesThreeExportConventions() throws {
        let signed = "Date;Amount;Description;Currency\n2026-11-01;-12,50;Coffee;EUR\n2026-11-02;30,00;Refund;EUR"
        let split = "Date;Debit;Credit;Description;Currency\n2026-11-01;12,50;;Coffee;EUR\n2026-11-02;;30,00;Refund;EUR"
        let indicator = "Date;Amount;DR/CR;Description;Currency\n2026-11-01;12,50;DR;Coffee;EUR\n2026-11-02;30,00;CR;Refund;EUR"
        for input in [signed, split, indicator] {
            let parsed = try CSVImporter.parse(input, fractionDigits: 2)
            #expect(parsed.rows.map(\.minorUnits) == [1250, 3000])
            #expect(parsed.rows.map(\.isMoneyIn) == [false, true])
            #expect(parsed.rows.map(\.currencyCode) == ["EUR", "EUR"])
            #expect(parsed.skippedLines == 0)
        }
        #expect(CSVImporter.inspect(indicator)?.suggested.type == 2)
    }

    @Test func contradictoryOrUnknownExplicitDirectionNeverBecomesIncome() throws {
        let input = "Date;Amount;Direction\n2026-11-01;-5;CR\n2026-11-02;20;unknown\n2026-11-03;10;DR\n2026-11-04;30;CR"
        let parsed = try CSVImporter.parse(input, fractionDigits: 2)
        #expect(parsed.skippedLines == 2)
        #expect(parsed.rows.map(\.minorUnits) == [1000, 3000])
        #expect(parsed.rows.map(\.isMoneyIn) == [false, true])
        let split = "Date;Debit;Credit;DR/CR\n2026-11-01;10;;CR\n2026-11-02;;20;CR"
        let checked = try CSVImporter.parse(split, fractionDigits: 2)
        #expect(checked.skippedLines == 1)
        #expect(checked.rows.map(\.minorUnits) == [2000])
    }

    @Test func headerlessDataCannotBeSilentlyDiscardedAsColumnNames() {
        let input = "2026-11-01;-12,50;Coffee\n2026-11-02;30,00;Refund"
        #expect(CSVImporter.inspect(input) == nil)
        #expect(throws: CSVImporter.ImportError.noDateColumn) {
            try CSVImporter.parse(input, fractionDigits: 2, mapping: .init(date: 0, amount: 1, note: 2))
        }
    }
}


extension CSVImporterTests {
    @Test func mixedLineEndingsAndBOMPreserveMultilingualTableAndMinorUnits() throws {
        let input = "\u{FEFF}Statement export\r\nGenerated for review\nDate;Amount;DR/CR;Description;Currency\r\n2026-11-01;1250,50;DR;Дүкен;KZT\n2026-11-02;1500;DR;ラーメン;JPY\r\n2026-11-03;1,234;CR;Refund;KWD\n"
        let parsed = try CSVImporter.parse(input, fractionDigits: 2)
        #expect(parsed.rows.map(\.minorUnits) == [125050, 1500, 1234])
        #expect(parsed.rows.map(\.currencyCode) == ["KZT", "JPY", "KWD"])
        #expect(parsed.rows.map(\.isMoneyIn) == [false, false, true])
        #expect(parsed.skippedLines == 0)
    }

    @Test func ambiguousDirectionHeadersAreNotResolvedByColumnOrder() {
        let input = "Date;Amount;Direction;DR/CR\n2026-11-01;25;DR;CR"
        #expect(throws: CSVImporter.ImportError.ambiguousAmounts) {
            try CSVImporter.parse(input, fractionDigits: 2)
        }
        #expect(CSVImporter.inspect(input)?.suggested.type == nil)
    }
}
