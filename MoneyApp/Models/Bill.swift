import Foundation

/// A repeating payment that is counted before it happens.
struct Bill: Identifiable, Hashable, Codable, Sendable {
    enum Repeat: String, CaseIterable, Codable, Hashable, Sendable {
        case weekly, everyTwoWeeks, monthly, everyThreeMonths, yearly

        var title: LocalizedStringResource {
            switch self {
            case .weekly: "Every week"
            case .everyTwoWeeks: "Every 2 weeks"
            case .monthly: "Every month"
            case .everyThreeMonths: "Every 3 months"
            case .yearly: "Every year"
            }
        }
    }

    let id: UUID
    var name: String
    var amount: Money
    var dueDate: Date
    var repeats: Repeat
    /// When it was paid this period. `nil` means unpaid.
    var paidOn: Date?
    var systemImage: String
    /// Nil is the legacy built-in Bills category.
    var category: SpendCategory?
    /// Stable series identity and original calendar anchor; legacy bills seed their own series.
    var seriesID: UUID?
    var scheduleAnchor: Date?
    var occurrenceIndex: Int?
    /// A closed series retains its historical obligations but generates no more.
    var seriesClosed: Bool?
    /// Explicit opt-in; ordinary and legacy bills remain ordinary bills.
    var isSubscription: Bool?
    /// Stable identity across prospective schedule edits. Nil for legacy records.
    var subscriptionLineageID: UUID?
    /// Finite schedule, fully materialized at creation. Not a subscription.
    /// The existing seriesID and zero-based occurrenceIndex identify its parts.
    var installmentCount: Int?

    var isInstallment: Bool { installmentCount != nil }

    var hasValidInstallmentMetadata: Bool {
        guard let count = installmentCount else { return true }
        guard (2...120).contains(count), seriesID != nil, let index = occurrenceIndex,
              (0..<count).contains(index), let anchor = scheduleAnchor,
              anchor.timeIntervalSinceReferenceDate.isFinite,
              dueDate.timeIntervalSinceReferenceDate.isFinite, dueDate >= anchor,
              repeats == .monthly, isSubscription != true, subscriptionLineageID == nil,
              amount.minorUnits > 0 else { return false }
        return true
    }

    /// Validate groups before accepting persisted or synchronized data.
    /// Cancelled future occurrences may be absent; retained history is closed.
    static func validInstallmentGroups(_ bills: [Bill]) -> Bool {
        for group in Dictionary(grouping: bills, by: \.recurringID).values where group.contains(where: \.isInstallment) {
            guard let first = group.first, let count = first.installmentCount,
                  first.hasValidInstallmentMetadata,
                  group.allSatisfy({ $0.hasValidInstallmentMetadata &&
                      $0.installmentCount == count && $0.seriesID == first.seriesID &&
                      $0.scheduleAnchor == first.scheduleAnchor &&
                      $0.amount.currencyCode == first.amount.currencyCode &&
                      ($0.seriesClosed == true) == (first.seriesClosed == true) }),
                  Set(group.map(\.id)).count == group.count,
                  Set(group.compactMap(\.occurrenceIndex)).count == group.count,
                  first.seriesClosed == true || group.count == count else { return false }
            // Absolute date ordering is independent of the current time zone.
            let ordered = group.sorted { ($0.occurrenceIndex ?? -1) < ($1.occurrenceIndex ?? -1) }
            if let initial = ordered.first, initial.occurrenceIndex == 0, initial.dueDate != initial.scheduleAnchor { return false }
            for (earlier, later) in zip(ordered, ordered.dropFirst()) {
                guard earlier.dueDate < later.dueDate else { return false }
            }
            var sum = 0
            for bill in group {
                let next = sum.addingReportingOverflow(bill.amount.minorUnits)
                guard !next.overflow else { return false }
                sum = next.partialValue
            }
        }
        return true
    }

    /// Divide exact minor units across monthly dates anchored to the first due
    /// date. The first remainder occurrences receive one extra minor unit.
    static func installmentSchedule(template: Bill, count: Int, seriesID: UUID,
                                    calendar: Calendar) -> [Bill]? {
        guard (2...120).contains(count), template.amount.minorUnits >= count,
              template.dueDate.timeIntervalSinceReferenceDate.isFinite,
              template.paidOn == nil, template.isSubscription != true,
              !template.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let anchor = calendar.startOfDay(for: template.dueDate)
        let base = template.amount.minorUnits / count
        let remainder = template.amount.minorUnits % count
        var result: [Bill] = []
        for index in 0..<count {
            guard let due = calendar.date(byAdding: .month, value: index, to: anchor),
                  due.timeIntervalSinceReferenceDate.isFinite,
                  result.last.map({ due > $0.dueDate }) ?? true else { return nil }
            var bill = Bill(name: template.name,
                            amount: Money(minorUnits: base + (index < remainder ? 1 : 0), currencyCode: template.amount.currencyCode),
                            dueDate: due, repeats: .monthly, systemImage: template.systemImage,
                            category: template.category, isSubscription: false)
            bill.seriesID = seriesID
            bill.scheduleAnchor = anchor
            bill.occurrenceIndex = index
            bill.installmentCount = count
            result.append(bill)
        }
        return result
    }

    init(
        id: UUID = UUID(),
        name: String,
        amount: Money,
        dueDate: Date,
        repeats: Repeat = .monthly,
        paidOn: Date? = nil,
        systemImage: String = "doc.text",
        category: SpendCategory? = nil,
        isSubscription: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.amount = amount
        self.dueDate = dueDate
        self.repeats = repeats
        self.paidOn = paidOn
        self.systemImage = systemImage
        self.category = category
        self.isSubscription = isSubscription
    }

    /// Frozen estimate for the obligation, in the plan currency.
    /// Original units remain authoritative for settlement.
    var planValuation: Money?

    func reservedUnits(in currency: String, rates: RateTable? = nil, unresolvedHold: Int = Int.max) -> Int {
        if amount.currencyCode == currency { return amount.minorUnits }
        if let planValuation, planValuation.currencyCode == currency { return planValuation.minorUnits }
        if let converted = rates?.convert(amount, to: currency) { return converted.minorUnits }
        // No dimensionally valid conversion: reserve the available budget, not a guessed rate.
        return max(0, unresolvedHold)
    }

    /// In another currency with no value in the plan's: its valuation is unresolved.
    func isValuationPending(planCurrency: String) -> Bool {
        amount.currencyCode != planCurrency && planValuation?.currencyCode != planCurrency
    }

    var isPaid: Bool { paidOn != nil }
    var recurringID: UUID { seriesID ?? id }
    var subscriptionIdentity: UUID { subscriptionLineageID ?? recurringID }
}
