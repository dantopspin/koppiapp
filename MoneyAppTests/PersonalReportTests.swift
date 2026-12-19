import Foundation
import PDFKit
import Testing
@testable import MoneyApp

@MainActor
struct PersonalReportTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private var day: Date { Date(timeIntervalSince1970: 1_800_057_600) }
    private var range: HistoryDateRange { .init(start: day, end: day) }
    private func card(_ code: String) -> Card {
        Card(name: "Test " + code, currencyCode: code, tint: .violet, openingBalance: 0)
    }
    private func report(_ payments: [Payment], cards: [Card], notes: Bool = false,
                        budget: PersonalReportData.Budget? = nil) throws -> PersonalReportData {
        try PersonalReportData(payments: payments, cards: cards, customCategories: [],
            range: range, now: day, calendar: calendar, locale: Locale(identifier: "en_US"),
            includeNotes: notes, budget: budget)
    }
    private func payment(_ units: Int, card: Card, kind: Payment.Kind = .moneyOut, note: String = "",
                         date: Date? = nil, category: SpendCategory = .groceries) -> Payment {
        Payment(kind: kind, amount: Money(minorUnits: units, currencyCode: card.currencyCode),
                category: category, cardID: card.id, note: note, date: date ?? day)
    }

    @Test func currenciesStaySeparateTransfersExcludedAndSplitsPreserved() throws {
        let tenge = card("KZT"), yen = card("JPY")
        var split = payment(100_000, card: tenge)
        split.categoryAllocations = [
            .init(category: .groceries, minorUnits: 65_000),
            .init(category: .transport, minorUnits: 35_000)
        ]
        let salary = payment(500_000, card: tenge, kind: .moneyIn, category: .income)
        let otherCurrency = payment(1_200, card: yen)
        let transfer = Payment(kind: .move, amount: Money(minorUnits: 3000, currencyCode: "KZT"),
            category: .other, cardID: tenge.id, date: day, destinationCardID: yen.id,
            destinationAmount: Money(minorUnits: 10, currencyCode: "JPY"))
        let legacy = payment(100, card: tenge, kind: .move)
        let value = try report([transfer, split, otherCurrency, salary, legacy], cards: [tenge, yen])
        #expect(value.transactions.count == 5)
        #expect(value.currencies == [
            .init(currencyCode: "JPY", income: 0, expenses: 1200),
            .init(currencyCode: "KZT", income: 500_000, expenses: 100_000)
        ])
        #expect(value.currencies.last?.net == 400_000)
        #expect(value.categories.filter { $0.currencyCode == "KZT" }.map(\.units) == [65_000, 35_000])
        #expect(value.transactions.first { $0.id == transfer.id }?.destinationAmount?.minorUnits == 10)
        #expect(value.transactions.first { $0.id == legacy.id }?.destinationAmount == nil)
        #expect(value.transactions.first { $0.id == split.id }?.allocations.map(\.amount.minorUnits) == [65_000, 35_000])
    }

    @Test func dayBoundariesAndNoteOptIn() throws {
        let cash = card("USD")
        let start = calendar.startOfDay(for: day)
        let end = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let first = payment(101, card: cash, note: "private note", date: start)
        let last = payment(102, card: cash, date: end.addingTimeInterval(-1))
        let future = payment(500, card: cash, date: end)
        let prior = payment(700, card: cash, date: start.addingTimeInterval(-1))
        let hidden = try report([first, last, future, prior], cards: [cash])
        #expect(hidden.transactions.map(\.id) == [first.id, last.id])
        #expect(hidden.transactions.allSatisfy { $0.note == nil })
        let visible = try report([first], cards: [cash], notes: true)
        #expect(visible.transactions.first?.note == "private note")
    }

    @Test func invalidSharedDuplicateAndOverflowedRecordsFailClosed() throws {
        let cash = card("KZT")
        let good = payment(1, card: cash)
        var shared = good
        shared.addedBy = "someone"
        #expect(throws: PersonalReportError.invalidRecords) { try report([shared], cards: [cash]) }
        #expect(throws: PersonalReportError.invalidRecords) { try report([good, good], cards: [cash]) }
        let huge = payment(Int.max, card: cash)
        #expect(throws: PersonalReportError.totalsOverflow) { try report([huge, good], cards: [cash]) }
        var badSplit = payment(100, card: cash)
        badSplit.categoryAllocations = [.init(category: .groceries, minorUnits: 50), .init(category: .other, minorUnits: 10)]
        #expect(throws: PersonalReportError.invalidRecords) { try report([badSplit], cards: [cash]) }
    }

    @Test func futureRangeAndUnrelatedBudgetRejected() throws {
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: day))
        #expect(throws: PersonalReportError.invalidRange) {
            try PersonalReportData.Range(.init(start: day, end: tomorrow), now: day, calendar: calendar)
        }
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: day))
        let prior = try PersonalReportData.Range(.init(start: yesterday, end: yesterday), now: day, calendar: calendar)
        let budget = try #require(PersonalReportData.Budget(range: prior, currencyCode: "USD", limit: 5000, spent: 300, reserved: 100))
        #expect(throws: PersonalReportError.invalidRange) { try report([], cards: [], budget: budget) }
    }

    @Test func allocationSegmentsDoNotDoubleCountOrClampOverspend() throws {
        let normal = try #require(BudgetAllocationSegments(limit: 1000, spent: 500, reserved: 200))
        #expect(normal.spent == 500 && normal.reserved == 200 && normal.available == 300 && normal.overBy == 0)
        let over = try #require(BudgetAllocationSegments(limit: 1000, spent: 900, reserved: 500))
        #expect(over.spent == 900 && over.reserved == 100 && over.available == 0 && over.overBy == 400)
        let allSpent = try #require(BudgetAllocationSegments(limit: 1000, spent: 1500, reserved: 100))
        #expect(allSpent.spent == 1000 && allSpent.reserved == 0 && allSpent.overBy == 600)
        #expect(BudgetAllocationSegments(limit: 1, spent: Int.max, reserved: 1) == nil)
        #expect(BudgetAllocationSegments(limit: 0, spent: 0, reserved: 0) == nil)
    }

    @Test func chartTiesUseStableCustomIdentity() {
        let a = SpendCategory.custom(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let b = SpendCategory.custom(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        let one = ChartsModel.Slice(category: a, total: 50)
        let two = ChartsModel.Slice(category: b, total: 50)
        let large = ChartsModel.Slice(category: .bills, total: 100)
        #expect(ChartsModel.orderedSlices([two, one, large]).map(\.category) == [large.category, a, b])
        #expect(ChartsModel.orderedSlices([one, large, two]).map(\.category) == [large.category, a, b])
    }

    @Test func unconfiguredAndNonPersonalStoreCannotExport() async throws {
        let suite = "PersonalReportTest-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasFinishedOnboarding")
        let lock = AppLock(defaults: defaults)
        let store = MoneyStore(snapshot: .empty(currencyCode: "USD", now: day, calendar: calendar),
                               now: day, calendar: calendar)
        let options = PersonalPDFExportSession.Options(range: range, includeNotes: true, locale: Locale(identifier: "en_US"))
        let unconfigured = PersonalPDFExportSession(store: store, lock: lock)
        #expect(!unconfigured.canExport)
        await #expect(throws: PersonalReportError.unavailable) { try await unconfigured.export(options) }
        let nonPersonal = PersonalPDFExportSession(store: store, lock: lock, personalIsVisible: { true })
        #expect(!nonPersonal.canExport)
        await #expect(throws: PersonalReportError.unavailable) { try await nonPersonal.export(options) }
        nonPersonal.invalidate()
    }

    @Test func oversizedNoteRefusesPartialDocument() async throws {
        let cash = card("USD")
        let row = payment(1, card: cash, note: String(repeating: "very long note ", count: 3_000))
        let data = try report([row], cards: [cash], notes: true)
        let writer = PersonalReportPDFWriter()
        await #expect(throws: PersonalReportError.layoutTooLarge) { try await writer.write(data) }
    }

    @Test func generatedPDFHasMultiplePagesAndNotesOnlyWhenRequested() async throws {
        let cash = card("USD")
        let rows = (0..<150).map { index in payment(100 + index, card: cash, note: "PrivateMarker\(index)") }
        let writer = PersonalReportPDFWriter()
        let hidden = try await writer.write(try report(rows, cards: [cash]))
        defer { try? FileManager.default.removeItem(at: hidden.deletingLastPathComponent()) }
        let pdf = try #require(PDFDocument(url: hidden))
        #expect(pdf.pageCount > 1)
        let text = pdf.string ?? ""
        #expect(!text.contains("PrivateMarker"))
        #expect(text.contains("Koppi financial report"))
        #expect(text.components(separatedBy: "Transactions").count > 2)
        let visible = try await writer.write(try report(Array(rows.prefix(2)), cards: [cash], notes: true))
        defer { try? FileManager.default.removeItem(at: visible.deletingLastPathComponent()) }
        let withNotes = try #require(PDFDocument(url: visible))
        #expect(withNotes.string?.contains("PrivateMarker0") == true)
        #expect(withNotes.string?.contains("PrivateMarker1") == true)
    }
}
