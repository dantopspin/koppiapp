import Foundation

enum PersonalReportError: Error, Equatable, Sendable {
    case unavailable, invalidRange, invalidRecords, tooManyTransactions, totalsOverflow, layoutTooLarge, couldNotWrite, stale
}

/// Immutable document input. All figures use the account's original units.
/// This is a report of recorded movements, NOT a bank statement, balance
/// reconciliation, restore file or estimate of an account's net worth.
struct PersonalReportData: Sendable {
    static let maximumTransactions = 10_000
    private static let maximumDocumentTextBytes = 4 * 1024 * 1024

    struct Range: Equatable, Sendable {
        let start: Date
        let through: Date
        let endExclusive: Date

        init(_ selected: HistoryDateRange, now: Date, calendar: Calendar) throws {
            guard selected.start.timeIntervalSinceReferenceDate.isFinite,
                  selected.end.timeIntervalSinceReferenceDate.isFinite,
                  now.timeIntervalSinceReferenceDate.isFinite else { throw PersonalReportError.invalidRange }
            start = calendar.startOfDay(for: min(selected.start, selected.end))
            through = calendar.startOfDay(for: max(selected.start, selected.end))
            guard through <= calendar.startOfDay(for: now),
                  let end = calendar.date(byAdding: .day, value: 1, to: through), end > through,
                  start <= through else { throw PersonalReportError.invalidRange }
            endExclusive = end
        }

        func contains(_ date: Date) -> Bool { date >= start && date < endExclusive }
    }

    struct CurrencySummary: Equatable, Sendable {
        let currencyCode: String
        let income: Int
        let expenses: Int
        var net: Int { income - expenses } // each nonnegative and representable
    }

    struct CategoryTotal: Equatable, Sendable {
        let currencyCode: String
        let category: SpendCategory
        let name: String
        let units: Int
    }

    struct Allocation: Equatable, Sendable {
        let category: SpendCategory
        let name: String
        let amount: Money
    }

    struct Transaction: Equatable, Sendable {
        let id: UUID
        let date: Date
        let kind: Payment.Kind
        let amount: Money
        let account: String?
        let categoryName: String
        let allocations: [Allocation]
        let destinationAccount: String?
        let destinationAmount: Money?
        let note: String?
    }

    /// Supplied only from the live cycle's reliable ChartsModel.utilization.
    /// Arbitrary ranges must not be compared with a whole-cycle budget.
    struct Budget: Equatable, Sendable {
        let range: Range
        let currencyCode: String
        let limit: Int
        let spent: Int
        let reserved: Int
        let segments: BudgetAllocationSegments

        init?(range: Range, currencyCode: String, limit: Int, spent: Int, reserved: Int) {
            guard PersonalReportData.validCurrency(currencyCode),
                  let segments = BudgetAllocationSegments(limit: limit, spent: spent, reserved: reserved) else { return nil }
            self.range = range
            self.currencyCode = currencyCode
            self.limit = limit
            self.spent = spent
            self.reserved = reserved
            self.segments = segments
        }
    }

    let range: Range
    let calendar: Calendar
    let locale: Locale
    let generatedAt: Date
    let includeNotes: Bool
    let currencies: [CurrencySummary]
    let categories: [CategoryTotal]
    let transactions: [Transaction]
    let budget: Budget?

    private struct Totals {
        var income = 0
        var expenses = 0
    }
    private struct CategoryKey: Hashable {
        let currency: String
        let category: SpendCategory
    }

    static func validCurrency(_ code: String) -> Bool {
        code.utf8.count == 3 && code.utf8.allSatisfy { (65...90).contains($0) }
    }

    /// No float conversion, live rates, guessed transfer leg, false zero,
    /// shared rows or loss of split allocations. Fail rather than clamp
    /// an overflow or print apparently complete but misleading data.
    init(payments: [Payment], cards: [Card], customCategories: [CustomCategory],
         range selected: HistoryDateRange, now: Date, calendar: Calendar,
         locale: Locale, includeNotes: Bool = false, budget: Budget? = nil) throws {
        let range = try Range(selected, now: now, calendar: calendar)
        self.range = range
        self.calendar = calendar
        self.locale = locale
        self.generatedAt = now
        self.includeNotes = includeNotes
        guard budget == nil || budget?.range == range else { throw PersonalReportError.invalidRange }
        self.budget = budget

        // Reject any legacy shared rows rather than silently passing them
        // through a Personal export. The production adapter also checks scope.
        guard payments.allSatisfy({ $0.addedBy == nil && $0.date.timeIntervalSinceReferenceDate.isFinite }),
              Set(cards.map(\.id)).count == cards.count,
              Set(customCategories.map(\.id)).count == customCategories.count else {
            throw PersonalReportError.invalidRecords
        }
        let names = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.name) })
        let customNames = Dictionary(uniqueKeysWithValues: customCategories.map { ($0.category, $0.name) })
        var localizedNames: [SpendCategory: String] = [:]
        func name(_ category: SpendCategory) -> String {
            if let found = customNames[category] ?? localizedNames[category] { return found }
            let value = AppLanguage.localized(category.title, locale: locale)
            localizedNames[category] = value
            return value
        }
        func adding(_ a: Int, _ b: Int) throws -> Int {
            let result = a.addingReportingOverflow(b)
            guard !result.overflow else { throw PersonalReportError.totalsOverflow }
            return result.partialValue
        }

        let selectedRows = payments.filter { range.contains($0.date) }
        guard selectedRows.count <= Self.maximumTransactions else { throw PersonalReportError.tooManyTransactions }
        guard Set(selectedRows.map(\.id)).count == selectedRows.count else { throw PersonalReportError.invalidRecords }

        var totals: [String: Totals] = [:]
        var byCategory: [CategoryKey: Int] = [:]
        var rows: [Transaction] = []
        var textBytes = 0
        func countText(_ text: String?) throws {
            guard let text else { return }
            let count = text.utf8.count
            guard count <= Self.maximumDocumentTextBytes - textBytes else { throw PersonalReportError.layoutTooLarge }
            textBytes += count
        }
        for payment in selectedRows.oldestFirst() {
            try Task.checkCancellation()
            let code = payment.amount.currencyCode
            guard Self.validCurrency(code), payment.amount.minorUnits > 0, payment.hasValidCategoryAllocations else {
                throw PersonalReportError.invalidRecords
            }
            if let received = payment.destinationAmount {
                guard payment.kind == .move, Self.validCurrency(received.currencyCode), received.minorUnits > 0 else {
                    throw PersonalReportError.invalidRecords
                }
            }
            var allocations: [Allocation] = []
            if payment.kind != .move {
                var total = totals[code, default: Totals()]
                if payment.kind == .moneyIn {
                    total.income = try adding(total.income, payment.amount.minorUnits)
                } else {
                    total.expenses = try adding(total.expenses, payment.amount.minorUnits)
                    for portion in payment.categoryUnits(total: payment.amount.minorUnits) {
                        let key = CategoryKey(currency: code, category: portion.category)
                        byCategory[key] = try adding(byCategory[key, default: 0], portion.minorUnits)
                        allocations.append(Allocation(category: portion.category, name: name(portion.category),
                            amount: Money(minorUnits: portion.minorUnits, currencyCode: code)))
                    }
                }
                totals[code] = total
            }
            try countText(names[payment.cardID])
            try countText(name(payment.category))
            try countText(payment.destinationCardID.flatMap { names[$0] })
            for allocation in allocations { try countText(allocation.name) }
            if includeNotes { try countText(payment.note) }
            rows.append(Transaction(id: payment.id, date: payment.date, kind: payment.kind,
                amount: payment.amount, account: names[payment.cardID],
                categoryName: name(payment.category), allocations: allocations,
                destinationAccount: payment.destinationCardID.flatMap { names[$0] },
                destinationAmount: payment.kind == .move ? payment.destinationAmount : nil,
                note: includeNotes && !payment.note.isEmpty ? payment.note : nil))
        }
        transactions = rows
        currencies = totals.keys.sorted().map { code in
            let total = totals[code] ?? Totals()
            return CurrencySummary(currencyCode: code, income: total.income, expenses: total.expenses)
        }
        categories = byCategory.map { key, units in
            CategoryTotal(currencyCode: key.currency, category: key.category, name: name(key.category), units: units)
        }.sorted {
            if $0.currencyCode != $1.currencyCode { return $0.currencyCode < $1.currencyCode }
            if $0.units != $1.units { return $0.units > $1.units }
            return $0.category.rawValue < $1.category.rawValue
        }
    }
}

/// Ephemeral value captured from the Personal store only at an explicit
/// export request. The worker projects it into safe document values; no
/// snapshot, account balance evidence or attachment bytes are written.
struct PersonalReportSource: Sendable {
    let payments: [Payment]
    let cards: [Card]
    let customCategories: [CustomCategory]
    let range: HistoryDateRange
    let now: Date
    let calendar: Calendar
    let locale: Locale
    let includeNotes: Bool
    let budget: PersonalReportData.Budget?
}
